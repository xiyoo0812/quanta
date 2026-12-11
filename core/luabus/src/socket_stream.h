#pragma once

#include "socket_mgr.h"

struct socket_stream : public socket_object
{
#ifdef IO_IOCP
    socket_stream(socket_mgr* mgr, uint32_t token, socket_t fd, LPFN_CONNECTEX connect_func);
#endif
    socket_stream(socket_mgr* mgr, uint32_t token, socket_t fd);

    ~socket_stream();
    bool get_remote_ip(std::string& ip) override;
    bool accept_socket(socket_t fd, const char ip[]);
    void connect(const sockaddr_in& addr, const char ip[], int timeout);
    bool update(int64_t now) override;
    bool do_connect();
    void try_connect();
    void close() override;
    void abort_shutdown(const char* reason) override;
    void abort_close(const char* reason);
    void set_codec(codec_base* codec) override { m_codec = codec; m_wait_codec = false; }
    void set_timeout(int duration) override { m_timeout = duration; }
    void set_nodelay(int flag) override { set_no_delay(m_fd, flag); }

    int get_sendbuf_size() override { return (int)m_send_buffer->size(); }
    int get_recvbuf_size() override { return (int)m_recv_buffer->size(); }

    bool send(const void* data, size_t data_len) override;
    bool sendv(const sendv_item items[], int count) override;
    void stream_send(const char* data, size_t data_len);

#ifdef IO_IOCP
    int m_ovl_ref = 0;
    WSAOVERLAPPED m_send_ovl;
    WSAOVERLAPPED m_recv_ovl;
    LPFN_CONNECTEX m_connect_func = nullptr;
    void on_complete(WSAOVERLAPPED* ovl) override;
#else
    void on_can_recv(size_t max_len, bool is_eof) override { do_recv(max_len, is_eof); }
    void on_can_send(size_t max_len, bool is_eof) override;
#endif

    void do_send(size_t max_len, bool is_eof);
    void do_recv(size_t max_len, bool is_eof);

    void dispatch_package();
    void on_error(const char err[]);
    void on_connect(bool ok, const char reason[]);

    sockaddr_in m_addr;
    int m_timeout = -1;
    char m_ip[INET_ADDRSTRLEN];

    int64_t m_last_recv_time = 0;
    int64_t m_connecting_time = 0;

    bool m_wait_codec = false;

    socket_mgr* m_mgr = nullptr;

    std::shared_ptr<luabuf> m_recv_buffer = std::make_shared<luabuf>();
    std::shared_ptr<luabuf> m_send_buffer = std::make_shared<luabuf>();
};
