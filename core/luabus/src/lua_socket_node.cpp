#include "stdafx.h"
#include "lua_socket_node.h"

lua_socket_node::lua_socket_node(stdsptr<socket_mgr> mgr, stdsptr<node_registry> reg, uint32_t token,
        lua_State* L, proto_type type, const char* ip, codec_base* net_codec, codec_base* lua_codec)
        : m_ip(ip != nullptr ? ip : ""), m_token(token), m_type(type), m_L(L),
          m_codec(net_codec), m_lua_codec(lua_codec), m_mgr(mgr), m_reg(reg) {
    m_lvm = std::make_shared<kit_state>(L);
    if (m_reg) {
        m_reg->map(token, this);
    }
    // 监听器/连接建立时就把拆包 codec 交给网络线程，避免早到的数据被判成 codec-is-null
    if (m_codec != nullptr) {
        m_mgr->set_codec(token, m_codec);
    }
}

lua_socket_node::~lua_socket_node() {
    close();
    if (m_reg) {
        m_reg->unmap(m_token, this);
    }
    m_router = nullptr;
    m_relay = nullptr;
    m_reg = nullptr;
    m_codec = nullptr;
    m_lua_codec = nullptr;
    m_mgr = nullptr;
}

void lua_socket_node::close() {
    if (m_closed) {
        return;
    }
    m_closed = true;
    if (m_token != 0 && m_mgr) {
        m_mgr->close(m_token);
    }
    m_router = nullptr;
}

int lua_socket_node::call_text(lua_State* L) {
    const char* data = nullptr;
    size_t data_len = 0;
    if (m_lua_codec) {
        data = (const char*)m_lua_codec->encode(L, 1, &data_len);
    } else {
        data = lua_tolstring(L, 1, &data_len);
    }
    if (data_len > 0 && data_len <= SOCKET_PACKET_MAX) {
        m_mgr->send(m_token, data, data_len);
        lua_pushinteger(L, data_len);
        return 1;
    }
    lua_pushinteger(L, 0);
    return 1;
}

int lua_socket_node::call_pb(lua_State* L) {
    if (m_lua_codec) {
        size_t data_len = 0;
        char* data = (char*)m_lua_codec->encode(L, 1, &data_len);
        if (data_len > 0) {
            m_mgr->send(m_token, data, data_len);
            lua_pushinteger(L, data_len);
            return 1;
        }
    }
    lua_pushinteger(L, 0);
    return 1;
}

lua_socket_node* lua_socket_node::spawn(uint32_t token, const char* ip) {
    auto node = new lua_socket_node(m_mgr, m_reg, token, m_L, m_type, ip, m_codec, m_lua_codec);
    node->set_relay(m_relay);
    node->set_router(m_router);
    return node;
}

void lua_socket_node::dispatch_connect(bool ok, const char* reason) {
    if (m_closed) {
        return;
    }
    m_lvm->object_call(this, "on_connect", nullptr, std::tie(), ok ? "ok" : reason);
}

void lua_socket_node::dispatch_error(const char* err) {
    if (m_closed) {
        return;
    }
    m_closed = true;
    m_router = nullptr;
    m_lvm->object_call(this, "on_error", nullptr, std::tie(), m_token, err);
}

void lua_socket_node::dispatch_package(slice* slice) {
    if (m_closed || slice == nullptr || slice->empty()) {
        return;
    }
    if (m_lua_codec == nullptr) {
        m_mgr->close(m_token);
        return;
    }
    // 事件的载荷是复制过的独立内存，这里把 codec 指向它再解码
    m_lua_codec->set_slice(slice);
    try {
        on_recv(slice);
    } catch (const std::length_error&) {
        // 半包/解码长度不足：丢弃该事件，等待后续数据
    } catch (const std::range_error&) {
        m_mgr->close(m_token);
    } catch (const std::exception& e) {
        m_lvm->object_call(this, "on_error", nullptr, std::tie(), m_token, e.what());
        m_mgr->close(m_token);
    }
}

void lua_socket_node::dispatch_accept(uint32_t token, const char* ip) {
    if (m_closed) {
        m_mgr->close(token);
        return;
    }
    auto node = spawn(token, ip);
    m_lvm->object_call(this, "on_accept", nullptr, std::tie(), node);
}

void lua_socket_node::on_recv(slice* slice) {
    switch (m_type) {
        case PROTO_PB: on_call_pb(slice); break;
        case PROTO_TEXT: on_call_text(slice); break;
        default: on_call_rpc(slice); break;
    }
}

void lua_socket_node::on_call_text(slice* slice) {
    m_lvm->object_call(this, "on_call_text", nullptr, m_lua_codec, std::tie(), slice->size());
}

void lua_socket_node::on_call_pb(slice* slice) {
    relay_header* header = (relay_header*)slice->peek(sizeof(relay_header));
    if (header == nullptr) {
        return;
    }
    if (m_relay) {
        switch (header->type) {
        case RELAY_SELF:
            m_lvm->object_call(this, "on_call_pb", nullptr, m_lua_codec, std::tie());
            break;
        case RELAY_BROADCAST:
            m_relay->do_forward_broadcast(header, slice->head(), slice->size());
            break;
        case RELAY_GROUP:
            m_relay->do_forward_group(header, slice->head(), slice->size());
            break;
        case RELAY_CLIENT:
            m_relay->do_forward_client(header, slice->head(), slice->size());
            break;
        case RELAY_SERVICE:
            m_relay->do_forward_service(header, m_node_id, slice->head(), slice->size());
            break;
        }
    } else {
        m_lvm->object_call(this, "on_call_pb", nullptr, m_lua_codec, std::tie());
    }
}

void lua_socket_node::on_rpc_reply(router_header* h, slice* slice) {
    if (m_relay) {
        auto service_id = m_relay->do_forward_relay(h, slice->head(), slice->size());
        if (service_id && m_router) {
            m_router->do_forward_relay(service_id, m_token, h, slice->head(), slice->size());
        }
    } else {
        m_lvm->object_call(this, "on_relay_rpc", nullptr, m_lua_codec, std::tie(), h->len, h->session_id, h->target_id, h->service_id);
    }
}

void lua_socket_node::on_call_rpc(slice* slice) {
    router_header* header = (router_header*)slice->erase(sizeof(router_header));
    if (header == nullptr) {
        return;
    }
    switch (header->type) {
    case FORWARD_SELF:
        m_lvm->object_call(this, "on_call_rpc", nullptr, m_lua_codec, std::tie(), header->len, header->session_id, header->flag);
        break;
    case FORWARD_RELAY:
        on_rpc_reply(header, slice);
        break;
    case FORWARD_TARGET:
        if (m_router) m_router->do_forward_target(m_token, header, slice->head(), slice->size());
        break;
    case FORWARD_MASTER:
        if (m_router) m_router->do_forward_master(m_token, header, slice->head(), slice->size());
        break;
    case FORWARD_HASH:
        if (m_router) m_router->do_forward_hash(m_token, header, slice->head(), slice->size());
        break;
    case FORWARD_BROADCAST:
        if (m_router) m_router->do_forward_broadcast(m_token, header, slice->head(), slice->size());
        break;
    }
}
