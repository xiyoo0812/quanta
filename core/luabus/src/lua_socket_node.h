#pragma once
#include "socket_relay.h"

class lua_socket_node;

// token -> Lua节点 的注册表，只允许 Lua 线程访问
// 由 lua_socket_mgr 与各个节点共同持有，避免节点在 mgr 先析构时访问野指针
class node_registry {
public:
    void map(uint32_t token, lua_socket_node* node) {
        m_nodes[token] = node;
    }

    void unmap(uint32_t token, lua_socket_node* node) {
        if (auto it = m_nodes.find(token); it != m_nodes.end() && it->second == node) {
            m_nodes.erase(it);
        }
    }

    lua_socket_node* find(uint32_t token) {
        if (auto it = m_nodes.find(token); it != m_nodes.end()) {
            return it->second;
        }
        return nullptr;
    }

private:
    std::unordered_map<uint32_t, lua_socket_node*> m_nodes;
};

// 节点只做两件事：把命令转成帧，把通道事件转成 Lua 回调
class lua_socket_node
{
public:
    lua_socket_node(stdsptr<socket_mgr> mgr, stdsptr<node_registry> reg, uint32_t token,
        proto_type type, const char* ip,
        codec_base* net_codec = nullptr, codec_base* lua_codec = nullptr);
    ~lua_socket_node();

    void close();

    uint32_t get_route_count() {
        return m_router ? m_router->get_route_count() : 0;
    }
    void set_timeout(int ms) {
        m_mgr->set_timeout(m_token, ms);
    }
    void set_nodelay(bool flag) {
        m_mgr->set_nodelay(m_token, flag);
    }
    void set_connect_callback(callable cb) {
         on_connect = std::move(cb);
    }
    void set_error_callback(callable cb) {
        on_error = std::move(cb);
    }
    void set_accept_callback(callable cb) {
        on_accept = std::move(cb);
    }
    void set_call_text_callback(callable cb) {
        on_call_text = std::move(cb);
    }
    void set_call_pb_callback(callable cb) {
        on_call_pb = std::move(cb);
    }
    void set_call_rpc_callback(callable cb) {
        on_call_rpc = std::move(cb);
    }
    void set_relay_rpc_callback(callable cb) {
        on_relay_rpc = std::move(cb);
    }
    void set_codec(codec_base* codec) {
        // 自定义 codec 目前只有单实例，两个线程共用；内置 RPC 走的是两份实例
        m_codec = codec;
        m_lua_codec = codec;
        m_mgr->set_codec(m_token, codec);
    }
    void set_relay(stdsptr<socket_relay> relay) {
        m_relay = relay;
    }
    void set_router(stdsptr<socket_router> router) {
        m_router = router;
    }

    int call_pb(lua_State* L);
    int call_text(lua_State* L);

    // 由 lua_socket_mgr 在 wait() 中派发事件
    void dispatch_connect(bool ok, const char* reason);
    void dispatch_error(const char* err);
    void dispatch_package(slice* slice);
    void dispatch_accept(uint32_t token, const char* ip);

    template <rpc_type RT>
    int forward_by_method(lua_State* L, uint32_t session_id, uint32_t target_id, uint8_t service_id, uint8_t flag) {
        size_t data_len = 0;
        char* data = (char*)m_codec->encode(L, 6, &data_len);
        uint32_t length = data_len + sizeof(router_header);
        if (length <= SOCKET_RPC_MSG_LEN) {
            router_header header;
            header.type = RT;
            header.len = length;
            header.flag = (proto_flag)flag;
            header.target_id = target_id;
            header.session_id = session_id;
            header.service_id = service_id;
            sendv_item items[] = { { &header, sizeof(router_header)}, {data, data_len} };
            m_mgr->sendv(m_token, items, _countof(items));
            lua_pushinteger(L, length);
            return 1;
        }
        int64_t err = -1 * length;
        lua_pushinteger(L, err);
        return 1;
    }

public:
    std::string m_ip;
    uint32_t m_token = 0;
    uint32_t m_node_id = 0;

private:
    lua_socket_node* spawn(uint32_t token, const char* ip);
    void on_recv(slice* slice);
    void handle_call_pb(slice* slice);
    void handle_call_rpc(slice* slice);
    void handle_call_text(slice* slice);
    void handle_rpc_reply(router_header* header, slice* slice);

    proto_type m_type;
    bool m_closed = false;
    callable on_error;
    callable on_accept;
    callable on_connect;
    callable on_call_pb;
    callable on_call_rpc;
    callable on_call_text;
    callable on_relay_rpc;
    codec_base* m_codec = nullptr;          // 网络线程侧：只做拆包
    codec_base* m_lua_codec = nullptr;      // Lua线程侧：解码/编码
    stdsptr<socket_mgr> m_mgr = nullptr;
    stdsptr<node_registry> m_reg = nullptr;
    stdsptr<socket_relay> m_relay = nullptr;
    stdsptr<socket_router> m_router = nullptr;
};
