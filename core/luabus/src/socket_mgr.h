#pragma once

#include "socket_helper.h"
#include "net_channel.h"
#include "net_waker.h"

#include <atomic>
#include <thread>

using namespace luakit;
using namespace luabus;

enum class link_status : uint8_t {
    LINK_INIT       = 0,
    LINK_CONNECTING = 1,
    LINK_CONNECTED  = 2,
    LINK_CLOSING    = 3,
    LINK_CLOSED     = 4,
};

// 协议类型
enum class proto_type : uint8_t {
    PROTO_PB        = 0,    // pb协议，pb
    PROTO_RPC       = 1,    // rpc协议，rpc
    PROTO_TEXT      = 2,    // text协议，mysql/mongo/http/wss/redis
    PROTO_MAX       = 4,    // max
};

// 协议掩码
enum class proto_flag : uint32_t {
    FLAG_RES        = 0,    // 协议回执/通知标记
    FLAG_REQ        = 1,    // 协议请求标记
    FLAG_ZIP        = 2,    // 协议压缩标记
    FLAG_CRYPT      = 4,    // 协议加密标记
    FLAG_UNREACH    = 8,    // 协议不可达
    FLAG_BAD        = 16,   // 协议 内容错误
};

using enum link_status;
using enum proto_type;
using enum proto_flag;

struct sendv_item {
    const void* data;
    size_t len;
};

// 连接对象只允许网络线程访问，Lua线程一律通过帧通道操作
struct socket_object {
    virtual ~socket_object() {};
    virtual bool update(int64_t now) = 0;
    virtual int get_sendbuf_size() { return 0; }
    virtual int get_recvbuf_size() { return 0; }
    virtual uint32_t get_token() { return m_token; }
    virtual uint32_t get_fd() { return m_fd; }
    virtual void close() { m_link_status = LINK_CLOSED; };
    virtual void abort_shutdown(const char* reason) { close(); }
    virtual bool get_remote_ip(std::string& ip) { return false; }
    virtual void set_timeout(int duration) { }
    virtual void set_nodelay(int flag) { }
    virtual bool send(const void* data, size_t data_len) { return false; }
    virtual bool sendv(const sendv_item items[], int count) { return false; };
    virtual void set_kind(uint32_t kind) { m_kind = kind; }
    virtual void set_token(uint32_t token) { m_token = token; }
    virtual void set_codec(codec_base* codec) { m_codec = codec; }
    virtual codec_base* get_codec() { return m_codec; }
    virtual bool is_same_kind(uint32_t kind) { return m_kind == kind; }

#ifdef IO_IOCP
    virtual void on_complete(WSAOVERLAPPED* ovl) = 0;
#else
    virtual void on_can_recv(size_t data_len = UINT_MAX, bool is_eof = false) {};
    virtual void on_can_send(size_t data_len = UINT_MAX, bool is_eof = false) {};
#endif

protected:
    uint32_t m_kind = 0;
    uint32_t m_token = 0;
    socket_t m_fd = INVALID_SOCKET;
    codec_base* m_codec = nullptr;
    link_status m_link_status = LINK_INIT;
};

// 网络线程模型（P0）：
//   1. socket_mgr 及其 objects 只归网络线程，fd 的创建在 Lua 线程完成后通过帧移交
//   2. Lua 线程只做三件事：预留 token、把命令/数据塞进 m_out、从 m_in 取事件
//   3. 所有回调（connect/accept/error/package）改为事件，由 Lua 线程在 wait() 里派发
class socket_mgr {
public:
    socket_mgr();
    ~socket_mgr();

    bool setup(int max_connection);

#ifdef IO_IOCP
    bool get_socket_funcs();
#endif

    // 线程生命周期
    void start();
    void stop();
    bool running() { return m_running.load(std::memory_order_acquire); }

    int poll_once(int64_t now, int timeout);

    // Lua 线程侧：创建监听/连接（fd 创建+绑定在本线程完成，便于同步返回错误）
    uint32_t create_listen(std::string& err, const char ip[], int port);
    uint32_t create_connect(std::string& err, const char ip[], int port, int timeout);

    // Lua 线程侧：命令与数据投递
    bool send(uint32_t token, const void* data, size_t data_len);
    bool sendv(uint32_t token, const sendv_item items[], int count);
    void broadcast(size_t kind, const void* data, size_t data_len);
    void broadgroup(std::span<const uint32_t> groups, const void* data, size_t data_len);
    void close(uint32_t token);
    void set_timeout(uint32_t token, int duration);
    void set_nodelay(uint32_t token, int flag);
    void set_codec(uint32_t token, codec_base* codec);

    // Lua 线程侧：事件等待与取用
    uint64_t prepare_wait() { return m_event.prepare(); }
    void wait_event(uint64_t seq, int timeout) { m_event.wait(seq, timeout); }
    void drained() { m_event.drained(); }
    bool pop_event(net_head& head, luabuf& buff);

    // 网络线程侧：事件推送
    bool push_event(uint16_t type, uint32_t token, uint32_t aux, const void* data, size_t len);
    bool push_data(uint32_t token, slice* slice);
    bool push_error(uint32_t token, const char* err);
    bool push_connect(uint32_t token, bool ok, const char* reason);
    bool push_accept(uint32_t ltoken, uint32_t token, const char* ip);

    // token 由 Lua 线程与网络线程共享自增，保证不重复
    uint32_t reserve_token() {
        uint32_t token = m_token.fetch_add(1, std::memory_order_relaxed) + 1;
        if (token == 0) {
            token = m_token.fetch_add(1, std::memory_order_relaxed) + 1;
        }
        return token;
    }

    void increase_count() { m_count.fetch_add(1, std::memory_order_relaxed); }
    void decrease_count() { m_count.fetch_sub(1, std::memory_order_relaxed); }
    bool is_full() { return m_count.load(std::memory_order_relaxed) >= m_max_count.load(std::memory_order_relaxed); }

    bool watch_listen(socket_t fd, socket_object* object);
    bool watch_accepted(socket_t fd, socket_object* object);
    bool watch_connecting(socket_t fd, socket_object* object);
    bool watch_connected(socket_t fd, socket_object* object);
    bool watch_send(socket_t fd, socket_object* object, bool enable);
    uint32_t accept_stream(uint32_t ltoken, socket_t fd, const char ip[]);

#ifdef IO_IOCP
    LPFN_CONNECTEX get_connect_func() { return m_connect_func; }
#endif

private:
    socket_object* get_object(uint32_t token) {
        if (auto it = m_objects.find(token); it != m_objects.end()) {
            return it->second;
        }
        return nullptr;
    }

    // 网络线程主循环
    void run(std::stop_token stoken);
    int apply_frames(int64_t deadline);
    void apply_frame(net_head& head, uint8_t* body);
    void close_all(const char* reason);

    void do_adopt_listen(uint32_t token, socket_t fd);
    void do_adopt_connect(uint32_t token, adopt_connect_payload* payload);
    void do_send_data(uint32_t token, const uint8_t* data, size_t len);
    void do_send_v(uint32_t token, const uint8_t* data, size_t len);
    void do_broadcast(const uint8_t* data, size_t len);
    void do_broad_group(const uint8_t* data, size_t len);
    void do_close(uint32_t token);
    void do_set_codec(uint32_t token, codec_base* codec);
    void do_set_timeout(uint32_t token, int duration);
    void do_set_nodelay(uint32_t token, int flag);

    // Lua 线程侧：投递帧
    bool push_frame(uint16_t type, uint32_t token, uint32_t aux, const void* data, size_t len);
    bool push_payload(uint16_t type, uint32_t token, uint32_t aux, const void* data, size_t len);

private:
#ifdef IO_IOCP
    LPFN_ACCEPTEX m_accept_func = nullptr;
    LPFN_CONNECTEX m_connect_func = nullptr;
    LPFN_GETACCEPTEXSOCKADDRS m_addrs_func = nullptr;
    HANDLE m_handle = INVALID_HANDLE_VALUE;
    std::vector<OVERLAPPED_ENTRY> m_events;
#endif

#ifdef IO_EPOLL
    int m_handle = -1;
    std::vector<epoll_event> m_events;
#endif

#ifdef IO_KQUEUE
    int m_handle = -1;
    std::vector<struct kevent> m_events;
#endif

#ifdef IO_POLL
    struct poll_arg {
        uint32_t token = 0;
        short ev = 0;
    };
    std::vector<struct pollfd> m_events;
    std::unordered_map<socket_t, poll_arg> m_event_map;
    bool poll_event_ctl(socket_t fd, uint32_t token, short fevts);
    socket_object* get_poll_object(uint32_t fd) {
        if (auto it = m_event_map.find(fd); it != m_event_map.end()) {
            return get_object(it->second.token);
        }
        return nullptr;
    }
#endif

    net_channel m_out;                  // Lua -> 网络
    net_channel m_in;                   // 网络 -> Lua
    net_waker m_waker;
    net_eventcount m_event;
    std::jthread m_thread;
    std::atomic<bool> m_running{ false };
    std::atomic<bool> m_shutdown{ false };
    std::atomic<uint32_t> m_count{ 0 };
    std::atomic<uint32_t> m_token{ 0 };
    std::atomic<uint32_t> m_max_count{ 0 };
    luabuf m_sendv_buf;                 // Lua线程侧，sendv 序列化暂存
    uint8_t m_apply_buf[NET_INLINE_SIZE];
    std::unordered_map<uint32_t, socket_object*> m_objects;
};
