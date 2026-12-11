#include "stdafx.h"
#include "lua_socket_mgr.h"

lua_socket_mgr::~lua_socket_mgr() {
    // 先停网络线程，之后节点析构时投递的帧会被安全丢弃
    if (m_mgr) {
        m_mgr->stop();
    }
}

bool lua_socket_mgr::setup(lua_State* L, int max_fd) {
    m_lvm = L;
    m_encode_codec.set_buff(&m_buf);
    m_lua_codec.set_buff(&m_lua_buf);
    m_decode_codec.set_buff(&m_dec_buf);
    m_registry = std::make_shared<node_registry>();
    m_mgr = std::make_shared<socket_mgr>();
    m_relay = std::make_shared<socket_relay>(m_mgr);
    // router 会在错误回执里编码数据，必须用编码 codec
    m_router = std::make_shared<socket_router>(m_mgr, &m_encode_codec);
    if (!m_mgr->setup(max_fd)) {
        return false;
    }
    m_mgr->start();
    return true;
}

int lua_socket_mgr::listen(lua_State* L, const char* ip, int port) {
    if (ip == nullptr || port <= 0) {
        return luakit::variadic_return(L, nullptr, "invalid param");
    }
    std::string err;
    uint32_t token = m_mgr->create_listen(err, ip, port);
    if (token == 0) {
        return luakit::variadic_return(L, nullptr, err);
    }
    proto_type ptype = (proto_type)luaL_optinteger(L, 3, (int)PROTO_RPC);
    codec_base* codec = ptype == PROTO_RPC ? &m_decode_codec : nullptr;
    auto listener = new lua_socket_node(m_mgr, m_registry, token, m_lvm, ptype, ip, codec, codec == nullptr ? nullptr : &m_lua_codec);
    listener->set_relay(m_relay);
    listener->set_router(m_router);
    return luakit::variadic_return(L, listener, "ok");
}

int lua_socket_mgr::connect(lua_State* L, const char* ip, int port, int timeout) {
    if (ip == nullptr) {
        return luakit::variadic_return(L, nullptr, "invalid param");
    }
    std::string err;
    uint32_t token = m_mgr->create_connect(err, ip, port, timeout);
    if (token == 0) {
        return luakit::variadic_return(L, nullptr, err);
    }
    proto_type ptype = (proto_type)luaL_optinteger(L, 4, (int)PROTO_RPC);
    codec_base* codec = ptype == PROTO_RPC ? &m_decode_codec : nullptr;
    auto socket_node = new lua_socket_node(m_mgr, m_registry, token, m_lvm, ptype, ip, codec, codec == nullptr ? nullptr : &m_lua_codec);
    return luakit::variadic_return(L, socket_node, "ok");
}

// P0 阶段这两个值走的是网络线程内部状态，暂不做跨线程采样
int lua_socket_mgr::get_sendbuf_size(uint32_t token) {
    return 0;
}

int lua_socket_mgr::get_recvbuf_size(uint32_t token) {
    return 0;
}

void lua_socket_mgr::set_codec(uint32_t token, codec_base* codec) {
    m_mgr->set_codec(token, codec);
}

int lua_socket_mgr::map_router(uint32_t node_id, int32_t token) {
    return m_router->map_router(node_id, token);
}

void lua_socket_mgr::map_client(uint32_t client_id, int32_t token) {
    m_relay->map_client(client_id, token);
}

std::vector<uint32_t> lua_socket_mgr::query_servers(uint32_t client_id){
    return m_relay->query_servers(client_id);
}

void lua_socket_mgr::map_group(uint32_t group_id, uint32_t client_id, bool enter) {
    m_relay->map_group(group_id, client_id, enter);
}

void lua_socket_mgr::map_server(uint32_t client_id, uint32_t server_id, uint32_t token) {
    m_relay->map_server(client_id, server_id, token);
}

bool lua_socket_mgr::check_service(uint32_t server_id, uint32_t client_id){
    return m_relay->check_service(server_id, client_id);
}

void lua_socket_mgr::set_relay_service(uint8_t id) {
    m_relay->set_relay_service(id);
}

int lua_socket_mgr::wait(int64_t now, int timeout) {
    (void)now;  // 超时判定已下移到网络线程
    int count = drain_events();
    if (count > 0) {
        return count;
    }
    if (timeout <= 0 || !m_mgr->running()) {
        return 0;
    }
    // seq 在入队前后各取一次，避免通知落在两次 drain 之间丢失
    uint64_t seq = m_mgr->prepare_wait();
    count = drain_events();
    if (count > 0) {
        return count;
    }
    m_mgr->wait_event(seq, timeout);
    return drain_events();
}

int lua_socket_mgr::drain_events() {
    int count = 0;
    net_head head;
    while (count < NET_DRAIN_MAX) {
        m_evt_buf.clean();
        if (!m_mgr->pop_event(head, m_evt_buf)) {
            break;
        }
        if (is_ref_frame(head.type)) {
            // 大包走堆块引用，长度在 aux 里，载荷是 8 字节指针
            uint8_t* block = nullptr;
            if (head.len >= sizeof(block)) {
                memcpy(&block, m_evt_buf.head(), sizeof(block));
            }
            if (block == nullptr) {
                count++;
                continue;
            }
            slice body(block, head.aux);
            dispatch_event(head, &body);
            free(block);
        } else {
            dispatch_event(head, m_evt_buf.get_slice(head.len));
        }
        count++;
    }
    m_mgr->drained();
    return count;
}

void lua_socket_mgr::dispatch_event(net_head& head, slice* body) {
    uint16_t type = base_frame(head.type);
    auto node = m_registry->find(head.token);
    if (node == nullptr) {
        return;
    }
    switch (type) {
    case event_id::e_connect_ok:
        node->dispatch_connect(true, body != nullptr ? (cpchar)body->head() : "ok");
        break;
    case event_id::e_connect_fail:
        node->dispatch_connect(false, body != nullptr ? (cpchar)body->head() : "connect-failed");
        break;
    case event_id::e_accept_new:
        node->dispatch_accept(head.aux, body != nullptr ? (cpchar)body->head() : "");
        break;
    case event_id::e_recv_data:
        node->dispatch_package(body);
        break;
    case event_id::e_conn_error: {
        size_t len = body != nullptr ? body->size() : 0;
        if (len > 0) len -= 1;  // 去掉投递时带上的结尾 0
        std::string err = body != nullptr ? std::string((cpchar)body->head(), len) : std::string("connection-error");
        node->dispatch_error(err.c_str());
        break;
    }
    default:
        break;
    }
}

int lua_socket_mgr::broadcast(lua_State* L, codec_base* codec, uint32_t kind) {
    size_t data_len = 0;
    char* data = (char*)codec->encode(L, 3, &data_len);
    if (data_len <= SOCKET_RPC_MSG_LEN) {
        //发送数据
        m_mgr->broadcast(kind, data, data_len);
        lua_pushboolean(L, true);
        return 1;
    }
    lua_pushboolean(L, false);
    return 1;
}

int lua_socket_mgr::broadgroup(lua_State* L, codec_base* codec) {
    size_t data_len = 0;
    auto groups = lua_to_native<std::vector<uint32_t>>(L, 2);
    char* data = (char*)codec->encode(L, 3, &data_len);
    if (data_len <= SOCKET_RPC_MSG_LEN) {
        //发送数据
        m_mgr->broadgroup(groups, data, data_len);
        lua_pushboolean(L, true);
        return 1;
    }
    lua_pushboolean(L, false);
    lua_pushstring(L, "send data large than 8M!");
    return 2;
}
