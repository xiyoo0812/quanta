#include "stdafx.h"
#include "socket_helper.h"
#include "socket_mgr.h"
#include "socket_stream.h"
#include "socket_listener.h"
#include "socket_dns.h"

#include <cstring>

#ifdef IO_IOCP
#pragma comment(lib, "Ws2_32.lib")
#endif

socket_mgr::socket_mgr() {
#ifdef IO_IOCP
    WORD    wVersion = MAKEWORD(2, 2);
    WSADATA wsaData;
    WSAStartup(wVersion, &wsaData);
#endif
}

socket_mgr::~socket_mgr() {
    stop();
    for (auto& node : m_objects) {
        delete node.second;
    }
    m_objects.clear();
    m_events.clear();
    m_waker.close();

#ifdef IO_IOCP
    if (m_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(m_handle);
        m_handle = INVALID_HANDLE_VALUE;
    }
    WSACleanup();
#endif

#if defined(IO_EPOLL) || defined(IO_KQUEUE)
    if (m_handle != -1) {
        ::close(m_handle);
        m_handle = -1;
    }
#endif
}

bool socket_mgr::setup(int max_connection) {
#ifdef IO_IOCP
    m_handle = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 0);
    if (m_handle == INVALID_HANDLE_VALUE)
        return false;

    if (!get_socket_funcs())
        return false;

    if (!m_waker.open(m_handle))
        return false;
#endif

#ifdef IO_EPOLL
    m_handle = epoll_create(max_connection);
    if (m_handle == -1)
        return false;

    if (!m_waker.open(m_handle))
        return false;
#endif

#ifdef IO_KQUEUE
    m_handle = kqueue();
    if (m_handle == -1)
        return false;

    if (!m_waker.open(m_handle))
        return false;
#endif

#ifdef IO_POLL
    if (!m_waker.open())
        return false;
#endif

    m_max_count.store(max_connection, std::memory_order_relaxed);
    m_events.resize(max_connection);

#ifdef IO_POLL
    m_event_map.clear();
    m_events.clear();
    m_events.push_back(pollfd{ m_waker.read_fd(), POLLIN, 0 });
#endif

    return true;
}

void socket_mgr::start() {
    if (m_running.exchange(true, std::memory_order_acq_rel)) {
        return;
    }
    m_shutdown.store(false, std::memory_order_release);
    m_thread = std::jthread([this](std::stop_token stoken) {
        run(stoken);
    });
}

void socket_mgr::stop() {
    if (!m_running.exchange(false, std::memory_order_acq_rel)) {
        return;
    }
    m_thread.request_stop();
    m_waker.notify();
    if (m_thread.joinable()) {
        m_thread.join();
    }
    m_shutdown.store(true, std::memory_order_release);
    close_all("network-thread-stop");
}

void socket_mgr::run(std::stop_token stoken) {
    int64_t now = luakit::steady_ms();
    while (!stoken.stop_requested() && m_running.load(std::memory_order_acquire)) {
        apply_frames(now + NET_APPLY_BUDGET);
        poll_once(now, NET_POLL_TIME);
        now = luakit::steady_ms();
    }
}

void socket_mgr::close_all(const char* reason) {
    for (auto& [token, object] : m_objects) {
        object->abort_shutdown(reason);
    }
    int64_t now = luakit::steady_ms();
    for (int i = 0; i < 100 && !m_objects.empty(); ++i) {
        poll_once(now, 1);
        now = luakit::steady_ms();
    }
}

#ifdef IO_IOCP
bool socket_mgr::get_socket_funcs() {
    bool result = false;
    int ret = 0;
    socket_t fd = INVALID_SOCKET;
    DWORD bytes = 0;
    GUID func_guid = WSAID_ACCEPTEX;

    fd = socket(AF_INET, SOCK_STREAM, 0);
    if(fd == INVALID_SOCKET) goto Exit0;

    bytes = 0;
    func_guid = WSAID_ACCEPTEX;
    ret = WSAIoctl(fd, SIO_GET_EXTENSION_FUNCTION_POINTER, &func_guid, sizeof(func_guid), &m_accept_func, sizeof(m_accept_func), &bytes, nullptr, nullptr);
    if (ret == SOCKET_ERROR) goto Exit0;

    bytes = 0;
    func_guid = WSAID_CONNECTEX;
    ret = WSAIoctl(fd, SIO_GET_EXTENSION_FUNCTION_POINTER, &func_guid, sizeof(func_guid), &m_connect_func, sizeof(m_connect_func), &bytes, nullptr, nullptr);
    if (ret == SOCKET_ERROR) goto Exit0;

    bytes = 0;
    func_guid = WSAID_GETACCEPTEXSOCKADDRS;
    ret = WSAIoctl(fd, SIO_GET_EXTENSION_FUNCTION_POINTER, &func_guid, sizeof(func_guid), &m_addrs_func, sizeof(m_addrs_func), &bytes, nullptr, nullptr);
    if (ret == SOCKET_ERROR) goto Exit0;

    result = true;
Exit0:
    if (fd != INVALID_SOCKET) {
        closesocket(fd);
        fd = INVALID_SOCKET;
    }
    return result;
}
#endif

int socket_mgr::poll_once(int64_t now, int timeout) {
    auto it = m_objects.begin(), end = m_objects.end();
    while (it != end) {
        socket_object* object = it->second;
        if (!object->update(now)) {
#ifdef IO_POLL
            poll_event_ctl(object->get_fd(), it->first, 0);
#endif
            it = m_objects.erase(it);
            delete object;
            continue;
        }
        ++it;
    }
    int escape = luakit::steady_ms() - now;
    timeout = escape >= timeout ? 0 : timeout - escape;
    int64_t dbg_t0 = luakit::steady_ms();

#ifdef IO_IOCP
    ULONG event_count = 0;
    int ret = GetQueuedCompletionStatusEx(m_handle, &m_events[0], (ULONG)m_events.size(), &event_count, (DWORD)timeout, false);
    if (ret) {
        for (ULONG i = 0; i < event_count; i++) {
            OVERLAPPED_ENTRY& oe = m_events[i];
            if (m_waker.is_wake(oe.lpCompletionKey, oe.lpOverlapped)) {
                m_waker.on_wake();
                continue;
            }
            auto object = (socket_object*)oe.lpCompletionKey;
            if (object) {
                object->on_complete(oe.lpOverlapped);
            }
        }
    }
#endif

#ifdef IO_POLL
    int event_count = 0;
    int ret = ::poll(&m_events[0], (int)m_events.size(), timeout);
    if (ret == SOCKET_ERROR) {
        luakit::sleep(timeout);
        return event_count;
    }
    for (auto& pfd : m_events) {
        if (pfd.revents == 0) continue;
        if (pfd.fd == m_waker.read_fd()) {
            m_waker.on_wake();
            continue;
        }
        event_count++;
        auto object = get_poll_object(pfd.fd);
        if (object) {
            if (pfd.revents & POLLIN) object->on_can_recv();
            if (pfd.revents & POLLOUT) object->on_can_send();
        }
    }
#endif

#ifdef IO_EPOLL
    int event_count = ::epoll_wait(m_handle, &m_events[0], (int)m_events.size(), timeout);
    for (int i = 0; i < event_count; i++) {
        epoll_event& ev = m_events[i];
        if (ev.data.ptr == m_waker.tag()) {
            m_waker.on_wake();
            continue;
        }
        auto object = (socket_object*)ev.data.ptr;
        if (object == nullptr) continue;
        if (ev.events & EPOLLIN) object->on_can_recv();
        if (ev.events & EPOLLOUT) object->on_can_send();
    }
#endif

#ifdef IO_KQUEUE
    timespec time_wait;
    time_wait.tv_sec = timeout / 1000;
    time_wait.tv_nsec = (timeout % 1000) * 1000000;
    int event_count = kevent(m_handle, nullptr, 0, &m_events[0], (int)m_events.size(), timeout >= 0 ? &time_wait : nullptr);
    for (int i = 0; i < event_count; i++) {
        struct kevent& ev = m_events[i];
        if (ev.filter == EVFILT_USER && ev.udata == m_waker.tag()) {
            m_waker.on_wake();
            continue;
        }
        auto object = (socket_object*)ev.udata;
        if (object == nullptr) continue;
        if (ev.filter == EVFILT_READ) object->on_can_recv((size_t)ev.data, (ev.flags & EV_EOF) != 0);
        else if (ev.filter == EVFILT_WRITE) object->on_can_send((size_t)ev.data, (ev.flags & EV_EOF) != 0);
    }
#endif

    return (int)event_count;
}

uint32_t socket_mgr::create_listen(std::string& err, const char ip[], int port) {
    if (is_full()) {
        err = "too-many-connection";
        return 0;
    }

    socklen_t addr_len = 0;
    sockaddr_storage addr;
    if (!make_ip_addr(&addr, &addr_len, ip, port)) {
        err = "invalid-address";
        return 0;
    }

    socket_t fd = socket(addr.ss_family, SOCK_STREAM, IPPROTO_IP);
    if (fd == INVALID_SOCKET) {
        get_error_string(err, get_socket_error());
        return 0;
    }

    set_no_block(fd);
    set_reuseaddr(fd);
    set_close_on_exec(fd);

    // macOSX require addr_len to be the real len (ipv4/ipv6)
    if (::bind(fd, (sockaddr*)&addr, (int)addr_len) == SOCKET_ERROR) {
        get_error_string(err, get_socket_error());
        closesocket(fd);
        return 0;
    }

    if (::listen(fd, 200) == SOCKET_ERROR) {
        get_error_string(err, get_socket_error());
        closesocket(fd);
        return 0;
    }

    uint32_t token = reserve_token();
    increase_count();
    if (!push_frame(frame_id::f_adopt_listen, token, 0, &fd, sizeof(fd))) {
        decrease_count();
        closesocket(fd);
        err = "network-thread-not-ready";
        return 0;
    }
    return token;
}

uint32_t socket_mgr::create_connect(std::string& err, const char ip[], int port, int timeout) {
    if (is_full()) {
        err = "too-many-connection";
        return 0;
    }

    adopt_connect_payload payload;
    memset(&payload, 0, sizeof(payload));
    if (!resolver_ip((sockaddr*)&payload.addr, ip, port)) {
        err = "resolver-failed";
        return 0;
    }

    socket_t fd = socket(payload.addr.sin_family, SOCK_STREAM, IPPROTO_IP);
    if (fd == INVALID_SOCKET) {
        get_error_string(err, get_socket_error());
        return 0;
    }

    uint32_t token = reserve_token();
    payload.fd = (uint64_t)fd;
    payload.timeout = timeout;
    strncpy(payload.ip, ip, sizeof(payload.ip) - 1);

    increase_count();
    if (!push_frame(frame_id::f_adopt_connect, token, 0, &payload, sizeof(payload))) {
        decrease_count();
        closesocket(fd);
        err = "network-thread-not-ready";
        return 0;
    }
    return token;
}

bool socket_mgr::push_frame(uint16_t type, uint32_t token, uint32_t aux, const void* data, size_t len) {
    if (!running() || m_shutdown.load(std::memory_order_relaxed)) {
        return false;
    }
    if (len > NET_INLINE_SIZE) {
        return false;
    }
    if (!m_out.push(type, 0, token, aux, data, len)) {
        return false;
    }
    m_waker.notify();
    return true;
}

bool socket_mgr::push_payload(uint16_t type, uint32_t token, uint32_t aux, const void* data, size_t len) {
    if (!running() || m_shutdown.load(std::memory_order_relaxed)) {
        return false;
    }
    if (len <= NET_INLINE_SIZE) {
        if (!m_out.push(type, 0, token, aux, data, len)) {
            return false;
        }
        m_waker.notify();
        return true;
    }
    void* block = malloc(len);
    if (block == nullptr) {
        return false;
    }
    memcpy(block, data, len);
    void* ptr = block;
    if (!m_out.push(type | NET_REF_FLAG, 0, token, (uint32_t)len, &ptr, sizeof(ptr))) {
        free(block);
        return false;
    }
    m_waker.notify();
    return true;
}

bool socket_mgr::send(uint32_t token, const void* data, size_t data_len) {
    if (data_len == 0) {
        return false;
    }
    return push_payload(frame_id::f_send_data, token, 0, data, data_len);
}

bool socket_mgr::sendv(uint32_t token, const sendv_item items[], int count) {
    if (count <= 0 || count > 8) {
        return false;
    }
    size_t total = sizeof(uint32_t) + count * sizeof(uint32_t);
    for (int i = 0; i < count; i++) {
        total += items[i].len;
    }
    m_sendv_buf.clean();
    uint8_t* target = m_sendv_buf.peek_space(total);
    if (target == nullptr) {
        return false;
    }
    uint8_t* cursor = target;
    uint32_t pack = (uint32_t)count;
    memcpy(cursor, &pack, sizeof(uint32_t));
    cursor += sizeof(uint32_t);
    for (int i = 0; i < count; i++) {
        uint32_t len = (uint32_t)items[i].len;
        memcpy(cursor, &len, sizeof(uint32_t));
        cursor += sizeof(uint32_t);
    }
    for (int i = 0; i < count; i++) {
        if (items[i].len > 0) {
            memcpy(cursor, items[i].data, items[i].len);
            cursor += items[i].len;
        }
    }
    m_sendv_buf.pop_space(total);
    return push_payload(frame_id::f_send_v, token, 0, target, total);
}

void socket_mgr::broadcast(size_t kind, const void* data, size_t data_len) {
    if (data_len == 0) {
        return;
    }
    // 帧头只有一个 aux，kind 与载荷长度会打架，这里把 kind 放进载荷头部
    size_t total = sizeof(uint32_t) + data_len;
    m_sendv_buf.clean();
    uint8_t* target = m_sendv_buf.peek_space(total);
    if (target == nullptr) {
        return;
    }
    uint32_t kind32 = (uint32_t)kind;
    memcpy(target, &kind32, sizeof(kind32));
    memcpy(target + sizeof(kind32), data, data_len);
    m_sendv_buf.pop_space(total);
    push_payload(frame_id::f_broadcast, 0, 0, target, total);
}

void socket_mgr::broadgroup(std::span<const uint32_t> groups, const void* data, size_t data_len) {
    if (data_len == 0 || groups.empty()) {
        return;
    }
    size_t total = sizeof(uint32_t) + groups.size() * sizeof(uint32_t) + data_len;
    m_sendv_buf.clean();
    uint8_t* target = m_sendv_buf.peek_space(total);
    if (target == nullptr) {
        return;
    }
    uint8_t* cursor = target;
    uint32_t count = (uint32_t)groups.size();
    memcpy(cursor, &count, sizeof(uint32_t));
    cursor += sizeof(uint32_t);
    for (auto token : groups) {
        memcpy(cursor, &token, sizeof(uint32_t));
        cursor += sizeof(uint32_t);
    }
    memcpy(cursor, data, data_len);
    m_sendv_buf.pop_space(total);
    push_payload(frame_id::f_broad_group, 0, 0, target, total);
}

void socket_mgr::close(uint32_t token) {
    push_frame(frame_id::f_close_conn, token, 0, nullptr, 0);
}

void socket_mgr::set_timeout(uint32_t token, int duration) {
    push_frame(frame_id::f_set_timeout, token, (uint32_t)duration, nullptr, 0);
}

void socket_mgr::set_nodelay(uint32_t token, int flag) {
    push_frame(frame_id::f_set_nodelay, token, (uint32_t)flag, nullptr, 0);
}

void socket_mgr::set_codec(uint32_t token, codec_base* codec) {
    push_frame(frame_id::f_set_codec, token, 0, &codec, sizeof(codec));
}

int socket_mgr::apply_frames(int64_t deadline) {
    int count = 0;
    net_head head;
    while (count < NET_APPLY_MAX) {
        if (!m_out.peek(head)) {
            break;
        }
        m_out.pop_head(head);
        if (head.len > sizeof(m_apply_buf)) {
            // 正常投递不会产生超长内联帧，跳过以免污染后续帧
            m_out.skip_body(head.len);
            count++;
            continue;
        }
        if (head.len > 0) {
            m_out.pop_body(m_apply_buf, head.len);
        }
        apply_frame(head, m_apply_buf);
        count++;
        if ((count & 63) == 0 && luakit::steady_ms() >= deadline) {
            break;
        }
    }
    return count;
}

void socket_mgr::apply_frame(net_head& head, uint8_t* body) {
    uint16_t type = base_frame(head.type);
    bool ref = is_ref_frame(head.type);
    switch (type) {
    case frame_id::f_adopt_listen: {
        socket_t fd = INVALID_SOCKET;
        memcpy(&fd, body, sizeof(fd));
        do_adopt_listen(head.token, fd);
        break;
    }
    case frame_id::f_adopt_connect:
        do_adopt_connect(head.token, (adopt_connect_payload*)body);
        break;
    case frame_id::f_send_data: {
        if (ref) {
            uint8_t* block = nullptr;
            memcpy(&block, body, sizeof(block));
            do_send_data(head.token, block, head.aux);
            free(block);
        } else {
            do_send_data(head.token, body, head.len);
        }
        break;
    }
    case frame_id::f_send_v: {
        if (ref) {
            uint8_t* block = nullptr;
            memcpy(&block, body, sizeof(block));
            do_send_v(head.token, block, head.aux);
            free(block);
        } else {
            do_send_v(head.token, body, head.len);
        }
        break;
    }
    case frame_id::f_broadcast: {
        if (ref) {
            uint8_t* block = nullptr;
            memcpy(&block, body, sizeof(block));
            do_broadcast(block, head.aux);
            free(block);
        } else {
            do_broadcast(body, head.len);
        }
        break;
    }
    case frame_id::f_broad_group: {
        if (ref) {
            uint8_t* block = nullptr;
            memcpy(&block, body, sizeof(block));
            do_broad_group(block, head.aux);
            free(block);
        } else {
            do_broad_group(body, head.len);
        }
        break;
    }
    case frame_id::f_set_codec: {
        codec_base* codec = nullptr;
        memcpy(&codec, body, sizeof(codec));
        do_set_codec(head.token, codec);
        break;
    }
    case frame_id::f_set_timeout:
        do_set_timeout(head.token, (int)head.aux);
        break;
    case frame_id::f_set_nodelay:
        do_set_nodelay(head.token, (int)head.aux);
        break;
    case frame_id::f_close_conn:
        do_close(head.token);
        break;
    case frame_id::f_shutdown:
        m_running.store(false, std::memory_order_release);
        break;
    default:
        break;
    }
}

void socket_mgr::do_adopt_listen(uint32_t token, socket_t fd) {
#ifdef IO_IOCP
    auto* listener = new socket_listener(this, token, m_accept_func, m_addrs_func);
#else
    auto* listener = new socket_listener(this, token);
#endif
    listener->setup(fd);
    if (!watch_listen(fd, listener)) {
        push_error(token, "watch-listen-failed");
        delete listener;
        return;
    }
    m_objects[token] = listener;
}

void socket_mgr::do_adopt_connect(uint32_t token, adopt_connect_payload* payload) {
#ifdef IO_IOCP
    auto* stm = new socket_stream(this, token, (socket_t)payload->fd, m_connect_func);
#else
    auto* stm = new socket_stream(this, token, (socket_t)payload->fd);
#endif
    m_objects[token] = stm;
    stm->connect(payload->addr, payload->ip, payload->timeout);
}

void socket_mgr::do_send_data(uint32_t token, const uint8_t* data, size_t len) {
    auto object = get_object(token);
    if (object == nullptr) {
        return;
    }
    object->send(data, len);
}

void socket_mgr::do_send_v(uint32_t token, const uint8_t* data, size_t len) {
    auto object = get_object(token);
    if (object == nullptr) {
        return;
    }
    if (len < sizeof(uint32_t)) {
        return;
    }
    uint32_t count = 0;
    memcpy(&count, data, sizeof(uint32_t));
    if (count == 0 || count > 8) {
        return;
    }
    if (len < sizeof(uint32_t) + count * sizeof(uint32_t)) {
        return;
    }
    uint32_t lens[8] = { 0 };
    const uint8_t* cursor = data + sizeof(uint32_t);
    size_t total = 0;
    for (uint32_t i = 0; i < count; i++) {
        memcpy(&lens[i], cursor, sizeof(uint32_t));
        cursor += sizeof(uint32_t);
        total += lens[i];
    }
    if (len < sizeof(uint32_t) + count * sizeof(uint32_t) + total) {
        return;
    }
    sendv_item items[8];
    for (uint32_t i = 0; i < count; i++) {
        items[i].data = cursor;
        items[i].len = lens[i];
        cursor += lens[i];
    }
    object->sendv(items, (int)count);
}

void socket_mgr::do_broadcast(const uint8_t* data, size_t len) {
    if (len < sizeof(uint32_t)) {
        return;
    }
    uint32_t kind = 0;
    memcpy(&kind, data, sizeof(kind));
    const uint8_t* body = data + sizeof(kind);
    size_t body_len = len - sizeof(kind);
    for (auto& [token, object] : m_objects) {
        if (object->is_same_kind(kind)) {
            object->send(body, body_len);
        }
    }
}

void socket_mgr::do_broad_group(const uint8_t* data, size_t len) {
    if (len < sizeof(uint32_t)) {
        return;
    }
    uint32_t count = 0;
    memcpy(&count, data, sizeof(uint32_t));
    if (len < sizeof(uint32_t) + count * sizeof(uint32_t)) {
        return;
    }
    const uint8_t* cursor = data + sizeof(uint32_t);
    const uint8_t* body = cursor + count * sizeof(uint32_t);
    size_t body_len = len - sizeof(uint32_t) - count * sizeof(uint32_t);
    for (uint32_t i = 0; i < count; i++) {
        uint32_t token = 0;
        memcpy(&token, cursor, sizeof(uint32_t));
        cursor += sizeof(uint32_t);
        auto object = get_object(token);
        if (object) {
            object->send(body, body_len);
        }
    }
}

void socket_mgr::do_close(uint32_t token) {
    auto object = get_object(token);
    if (object) {
        object->close();
    }
}

void socket_mgr::do_set_codec(uint32_t token, codec_base* codec) {
    auto object = get_object(token);
    if (object) {
        object->set_codec(codec);
    }
}

void socket_mgr::do_set_timeout(uint32_t token, int duration) {
    auto object = get_object(token);
    if (object) {
        object->set_timeout(duration);
    }
}

void socket_mgr::do_set_nodelay(uint32_t token, int flag) {
    auto object = get_object(token);
    if (object) {
        object->set_nodelay(flag);
    }
}

bool socket_mgr::push_event(uint16_t type, uint32_t token, uint32_t aux, const void* data, size_t len) {
    if (m_shutdown.load(std::memory_order_relaxed)) {
        return false;
    }
    if (len <= NET_INLINE_SIZE) {
        if (!m_in.push(type, 0, token, aux, data, len)) {
            return false;
        }
        m_event.notify();
        return true;
    }
    void* block = malloc(len);
    if (block == nullptr) {
        return false;
    }
    memcpy(block, data, len);
    void* ptr = block;
    if (!m_in.push(type | NET_REF_FLAG, 0, token, (uint32_t)len, &ptr, sizeof(ptr))) {
        free(block);
        return false;
    }
    m_event.notify();
    return true;
}

bool socket_mgr::push_data(uint32_t token, slice* slice) {
    return push_event(event_id::e_recv_data, token, 0, slice->head(), slice->size());
}

bool socket_mgr::push_error(uint32_t token, const char* err) {
    return push_event(event_id::e_conn_error, token, 0, err, strlen(err) + 1);
}

bool socket_mgr::push_connect(uint32_t token, bool ok, const char* reason) {
    return push_event(ok ? event_id::e_connect_ok : event_id::e_connect_fail, token, 0, reason, strlen(reason) + 1);
}

bool socket_mgr::push_accept(uint32_t ltoken, uint32_t token, const char* ip) {
    return push_event(event_id::e_accept_new, ltoken, token, ip, strlen(ip) + 1);
}

bool socket_mgr::pop_event(net_head& head, luabuf& buff) {
    if (!m_in.peek(head)) {
        return false;
    }
    size_t need = head.len > 0 ? head.len : 1;
    uint8_t* dst = buff.peek_space(need);
    if (dst == nullptr) {
        return false;
    }
    m_in.pop_head(head);
    if (head.len > 0) {
        m_in.pop_body(dst, head.len);
    }
    buff.pop_space(head.len);
    return true;
}

#ifdef IO_POLL
bool socket_mgr::poll_event_ctl(socket_t fd, uint32_t token, short fevts) {
    if (fevts == 0) {
        m_event_map.erase(fd);
    } else {
        m_event_map[fd] = poll_arg{ token, fevts };
    }
    m_events.clear();
    m_events.push_back(pollfd{ m_waker.read_fd(), POLLIN, 0 });
    for (const auto& [efd, arg] : m_event_map) {
        m_events.push_back(pollfd{ efd, arg.ev, 0 });
    }
    return true;
}
#endif

bool socket_mgr::watch_listen(socket_t fd, socket_object* object) {
#ifdef IO_IOCP
    return CreateIoCompletionPort((HANDLE)fd, m_handle, (ULONG_PTR)object, 0) == m_handle;
#endif

#ifdef IO_POLL
    return poll_event_ctl(fd, object->get_token(), POLLIN);
#endif

#ifdef IO_EPOLL
    epoll_event ev;
    ev.data.ptr = object;
    ev.events = EPOLLIN | EPOLLET;
    return epoll_ctl(m_handle, EPOLL_CTL_ADD, fd, &ev) == 0;
#endif

#ifdef IO_KQUEUE
    struct kevent evt;
    EV_SET(&evt, fd, EVFILT_READ, EV_ADD, 0, 0, object);
    return kevent(m_handle, &evt, 1, nullptr, 0, nullptr) == 0;
#endif
}

bool socket_mgr::watch_accepted(socket_t fd, socket_object* object) {
#ifdef IO_IOCP
    return CreateIoCompletionPort((HANDLE)fd, m_handle, (ULONG_PTR)object, 0) == m_handle;
#endif

#ifdef IO_POLL
    return poll_event_ctl(fd, object->get_token(), POLLIN);
#endif

#ifdef IO_EPOLL
    epoll_event ev;
    ev.data.ptr = object;
    ev.events = EPOLLIN | EPOLLET;
    return epoll_ctl(m_handle, EPOLL_CTL_ADD, fd, &ev) == 0;
#endif

#ifdef IO_KQUEUE
    struct kevent evt[2];
    EV_SET(&evt[0], fd, EVFILT_READ, EV_ADD, 0, 0, object);
    EV_SET(&evt[1], fd, EVFILT_WRITE, EV_ADD | EV_DISABLE, 0, 0, object);
    return kevent(m_handle, evt, _countof(evt), nullptr, 0, nullptr) == 0;
#endif
}

bool socket_mgr::watch_connecting(socket_t fd, socket_object* object) {
#ifdef IO_IOCP
    return CreateIoCompletionPort((HANDLE)fd, m_handle, (ULONG_PTR)object, 0) == m_handle;
#endif

#ifdef IO_POLL
    return poll_event_ctl(fd, object->get_token(), POLLOUT);
#endif

#ifdef IO_EPOLL
    epoll_event ev;
    ev.data.ptr = object;
    ev.events = EPOLLOUT | EPOLLET;
    return epoll_ctl(m_handle, EPOLL_CTL_ADD, fd, &ev) == 0;
#endif

#ifdef IO_KQUEUE
    struct kevent evt;
    EV_SET(&evt, fd, EVFILT_WRITE, EV_ADD, 0, 0, object);
    return kevent(m_handle, &evt, 1, nullptr, 0, nullptr) == 0;
#endif
}

bool socket_mgr::watch_connected(socket_t fd, socket_object* object) {
#ifdef IO_IOCP
    return true;
#endif

#ifdef IO_POLL
    return poll_event_ctl(fd, object->get_token(), POLLIN);
#endif

#ifdef IO_EPOLL
    epoll_event ev;
    ev.data.ptr = object;
    ev.events = EPOLLIN | EPOLLET;
    return epoll_ctl(m_handle, EPOLL_CTL_MOD, fd, &ev) == 0;
#endif

#ifdef IO_KQUEUE
    struct kevent evt[2];
    EV_SET(&evt[0], fd, EVFILT_READ, EV_ADD, 0, 0, object);
    EV_SET(&evt[1], fd, EVFILT_WRITE, EV_ADD | EV_DISABLE, 0, 0, object);
    return kevent(m_handle, evt, _countof(evt), nullptr, 0, nullptr) == 0;
#endif
}

bool socket_mgr::watch_send(socket_t fd, socket_object* object, bool enable) {
#ifdef IO_IOCP
    return true;
#endif

#ifdef IO_POLL
    return poll_event_ctl(fd, object->get_token(), POLLIN | (enable ? POLLOUT : 0));
#endif

#ifdef IO_EPOLL
    epoll_event ev;
    ev.data.ptr = object;
    ev.events = EPOLLIN | (enable ? EPOLLOUT : 0) | EPOLLET;
    return epoll_ctl(m_handle, EPOLL_CTL_MOD, fd, &ev) == 0;
#endif

#ifdef IO_KQUEUE
    struct kevent evt;
    EV_SET(&evt, fd, EVFILT_WRITE, EV_ADD | (enable ? 0 : EV_DISABLE), 0, 0, object);
    return kevent(m_handle, &evt, 1, nullptr, 0, nullptr) == 0;
#endif
}

uint32_t socket_mgr::accept_stream(uint32_t ltoken, socket_t fd, const char ip[]) {
    uint32_t token = reserve_token();
    increase_count();
    auto* stm = new socket_stream(this, token, fd);
    if (!watch_accepted(fd, stm) || !stm->accept_socket(fd, ip)) {
        delete stm;
        push_error(ltoken, "accept-watch-failed");
        return 0;
    }
    stm->set_kind(ltoken);
    if (auto* listener = get_object(ltoken); listener != nullptr) {
        stm->set_codec(listener->get_codec());
    }
    m_objects[token] = stm;
    if (!push_accept(ltoken, token, ip)) {
        stm->close();
    }
    return token;
}
