#pragma once

#include "socket_helper.h"

#include <atomic>

#ifdef IO_EPOLL
#include <sys/eventfd.h>
#endif

// 生产端（Lua线程）入队后唤醒网络线程，避免纯超时轮询带来的延迟
// 四个后端分别使用 IOCP 投递包 / eventfd / EVFILT_USER / pipe
namespace luabus {

#ifdef IO_IOCP
    const ULONG_PTR NET_WAKE_KEY = 1;
#endif

#ifdef IO_KQUEUE
    const uintptr_t NET_WAKE_IDENT = 1;
#endif

    class net_waker {
    public:
        void* tag() { return this; }

        bool pending() { return m_pending.load(std::memory_order_acquire); }

#ifdef IO_IOCP
        bool open(HANDLE port) {
            m_port = port;
            return m_port != nullptr && m_port != INVALID_HANDLE_VALUE;
        }

        void notify() {
            if (!m_pending.exchange(true, std::memory_order_acq_rel)) {
                PostQueuedCompletionStatus(m_port, 0, NET_WAKE_KEY, nullptr);
            }
        }

        void on_wake() {
            m_pending.store(false, std::memory_order_release);
        }

        bool is_wake(ULONG_PTR key, void* ovl) {
            return key == NET_WAKE_KEY && ovl == nullptr;
        }

        void close() {
            m_port = nullptr;
            m_pending.store(false, std::memory_order_release);
        }
    private:
        HANDLE m_port = nullptr;
#endif

#ifdef IO_EPOLL
        bool open(int epfd) {
            m_fd = ::eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
            if (m_fd < 0) return false;
            epoll_event ev;
            ev.data.ptr = this;
            ev.events = EPOLLIN | EPOLLET;
            return ::epoll_ctl(epfd, EPOLL_CTL_ADD, m_fd, &ev) == 0;
        }

        void notify() {
            if (!m_pending.exchange(true, std::memory_order_acq_rel)) {
                uint64_t one = 1;
                ssize_t n = ::write(m_fd, &one, sizeof(one));
                (void)n;
            }
        }

        void on_wake() {
            uint64_t value = 0;
            while (::read(m_fd, &value, sizeof(value)) > 0) {}
            m_pending.store(false, std::memory_order_release);
        }

        void close() {
            if (m_fd >= 0) {
                ::close(m_fd);
                m_fd = -1;
            }
            m_pending.store(false, std::memory_order_release);
        }
    private:
        int m_fd = -1;
#endif

#ifdef IO_KQUEUE
        bool open(int kq) {
            m_kq = kq;
            struct kevent evt;
            EV_SET(&evt, NET_WAKE_IDENT, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, this);
            return ::kevent(m_kq, &evt, 1, nullptr, 0, nullptr) == 0;
        }

        void notify() {
            if (!m_pending.exchange(true, std::memory_order_acq_rel)) {
                struct kevent evt;
                EV_SET(&evt, NET_WAKE_IDENT, EVFILT_USER, 0, NOTE_TRIGGER, 0, this);
                ::kevent(m_kq, &evt, 1, nullptr, 0, nullptr);
            }
        }

        void on_wake() {
            m_pending.store(false, std::memory_order_release);
        }

        void close() {
            m_kq = -1;
            m_pending.store(false, std::memory_order_release);
        }
    private:
        int m_kq = -1;
#endif

#ifdef IO_POLL
        bool open() {
            socket_t fds[2] = { INVALID_SOCKET, INVALID_SOCKET };
            if (::pipe(fds) != 0) return false;
            m_rfd = fds[0];
            m_wfd = fds[1];
            set_no_block(m_rfd);
            set_no_block(m_wfd);
            return true;
        }

        void notify() {
            if (!m_pending.exchange(true, std::memory_order_acq_rel)) {
                char one = 1;
                ssize_t n = ::write(m_wfd, &one, 1);
                (void)n;
            }
        }

        void on_wake() {
            char buffer[128];
            while (::read(m_rfd, buffer, sizeof(buffer)) > 0) {}
            m_pending.store(false, std::memory_order_release);
        }

        socket_t read_fd() { return m_rfd; }

        void close() {
            if (m_rfd != INVALID_SOCKET) { ::close(m_rfd); m_rfd = INVALID_SOCKET; }
            if (m_wfd != INVALID_SOCKET) { ::close(m_wfd); m_wfd = INVALID_SOCKET; }
            m_pending.store(false, std::memory_order_release);
        }
    private:
        socket_t m_rfd = INVALID_SOCKET;
        socket_t m_wfd = INVALID_SOCKET;
#endif

    private:
        std::atomic<bool> m_pending{ false };
    };
}
