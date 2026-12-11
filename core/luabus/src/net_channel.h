#pragma once

#include "socket_helper.h"
#include "lua_ring.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>

// 网络线程与 Lua 线程之间的单向帧通道
// 约定：每个（Lua线程, 网络线程）对各有两条 spsc 环形队列
//   m_out: Lua线程生产 -> 网络线程消费（控制帧 + 发送数据）
//   m_in : 网络线程生产 -> Lua线程消费（连接事件 + 接收数据）
namespace luabus {

    const size_t NET_RING_SIZE   = 1024 * 1024;   // 每条环 1M
    const size_t NET_INLINE_SIZE = 8 * 1024;      // 内联载荷上限，超出走堆块引用
    const int    NET_POLL_TIME   = 10;            // 网络线程单次等待上限(ms)
    const int    NET_APPLY_BUDGET = 10;           // 单轮处理帧的时间预算(ms)
    const int    NET_APPLY_MAX   = 4096;          // 单轮处理帧的数量上限
    const int    NET_DRAIN_MAX   = 1024;          // Lua 单轮派发事件上限
    const int    NET_CONNECT_TIMEOUT = 5000;

    // 帧类型（Lua -> 网络），ref_flag 表示载荷是堆块引用
    namespace frame_id {
        const uint16_t f_adopt_listen  = 1;   // payload: socket_t
        const uint16_t f_adopt_connect = 2;   // payload: adopt_connect_payload
        const uint16_t f_send_data     = 3;   // payload: 业务数据
        const uint16_t f_send_v        = 4;   // payload: [u32 count][u32 len...][bytes...]
        const uint16_t f_broadcast     = 5;   // payload: 业务数据, aux = kind
        const uint16_t f_broad_group   = 6;   // payload: [u32 count][u32 token...][bytes...]
        const uint16_t f_set_codec     = 7;   // payload: codec_base*
        const uint16_t f_set_timeout   = 8;   // aux = timeout(ms)
        const uint16_t f_set_nodelay   = 9;   // aux = flag
        const uint16_t f_close_conn    = 10;
        const uint16_t f_shutdown      = 11;
    }

    // 事件类型（网络 -> Lua），ref_flag 表示载荷是堆块引用
    namespace event_id {
        const uint16_t e_connect_ok   = 1;
        const uint16_t e_connect_fail = 2;
        const uint16_t e_accept_new   = 3;   // token = 监听器, aux = 新连接
        const uint16_t e_recv_data    = 4;
        const uint16_t e_conn_error   = 5;
    }

    const uint16_t NET_REF_FLAG = 0x8000;

    inline bool is_ref_frame(uint16_t type) { return (type & NET_REF_FLAG) != 0; }
    inline uint16_t base_frame(uint16_t type) { return type & ~NET_REF_FLAG; }

#pragma pack(push, 1)
    // 帧头和事件头共用同一布局：type/code/token/aux/len
    // 网络->Lua 方向 code 用来存放关闭原因码，aux 用来存放堆块长度
    struct net_head {
        uint16_t type;
        uint16_t code;
        uint32_t token;
        uint32_t aux;
        uint32_t len;
    };

    struct adopt_connect_payload {
        uint64_t    fd;
        int32_t     timeout;
        char        ip[16];
        sockaddr_in addr;
    };
#pragma pack(pop)

    static_assert(sizeof(net_head) == 16, "net_head must be 16 bytes");

    class net_channel {
    public:
        bool push(uint16_t type, uint16_t code, uint32_t token, uint32_t aux, const void* data, size_t len) {
            net_head head = { type, code, token, aux, (uint32_t)len };
            return m_ring.push_pair((const uint8_t*)&head, sizeof(head), (const uint8_t*)data, len);
        }

        // 只有完整帧到手才返回 true，保证消费端不会读到半帧
        bool peek(net_head& head) {
            if (m_ring.size() < sizeof(head)) return false;
            if (m_ring.peek((uint8_t*)&head, sizeof(head)) != sizeof(head)) return false;
            return m_ring.size() >= sizeof(head) + head.len;
        }

        bool pop_head(net_head& head) {
            return m_ring.pop((uint8_t*)&head, sizeof(head));
        }

        bool pop_body(uint8_t* dst, size_t len) {
            if (len == 0) return true;
            return m_ring.pop(dst, len);
        }

        bool skip_body(size_t len) {
            if (len == 0) return true;
            return m_ring.skip(len);
        }

        size_t used() { return m_ring.size(); }
        size_t space() { return NET_RING_SIZE - m_ring.size(); }

    private:
        luakit::spscbuff<NET_RING_SIZE> m_ring;
    };

    // 跨线程等待计数：seq 用于避免丢唤醒，pending 用于合并通知
    class net_eventcount {
    public:
        uint64_t prepare() {
            return m_seq.load(std::memory_order_acquire);
        }

        void notify() {
            m_seq.fetch_add(1, std::memory_order_release);
            if (!m_pending.exchange(true, std::memory_order_acq_rel)) {
                std::lock_guard<std::mutex> guard(m_mtx);
                m_cv.notify_one();
            }
        }

        void drained() {
            m_pending.store(false, std::memory_order_release);
        }

        void wait(uint64_t seq, int timeout_ms) {
            std::unique_lock<std::mutex> lock(m_mtx);
            if (m_seq.load(std::memory_order_acquire) != seq) return;
            if (timeout_ms < 0) {
                m_cv.wait(lock, [&] { return m_seq.load(std::memory_order_acquire) != seq; });
                return;
            }
            m_cv.wait_for(lock, std::chrono::milliseconds(timeout_ms),
                [&] { return m_seq.load(std::memory_order_acquire) != seq; });
        }

    private:
        std::atomic<uint64_t> m_seq{ 0 };
        std::atomic<bool> m_pending{ false };
        std::mutex m_mtx;
        std::condition_variable m_cv;
    };
}
