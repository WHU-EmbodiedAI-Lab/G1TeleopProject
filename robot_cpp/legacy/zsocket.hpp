#pragma once
#include "legacy.hpp"
#include <zmq.h>

namespace g1::legacy {
class ZSocket {
    void *ctx_;
    void *sock_;
    void close() {
        if (sock_)
            zmq_close(sock_);
        if (ctx_)
            zmq_ctx_term(ctx_);
    }

  public:
    ZSocket(int kind, const string &endpoint, bool latest = false, int wait = 150)
        : ctx_(zmq_ctx_new()), sock_(ctx_ ? zmq_socket(ctx_, kind) : nullptr) {
        int one = 1, zero = 0, high = 4;
        const std::int64_t limit = 64 * 1024 * 1024;
        if (!sock_ || zmq_setsockopt(sock_, ZMQ_LINGER, &zero, sizeof zero) ||
            zmq_setsockopt(sock_, ZMQ_RCVTIMEO, &wait, sizeof wait) ||
            zmq_setsockopt(sock_, ZMQ_SNDTIMEO, &wait, sizeof wait) ||
            zmq_setsockopt(sock_, ZMQ_RCVHWM, &high, sizeof high) ||
            zmq_setsockopt(sock_, ZMQ_MAXMSGSIZE, &limit, sizeof limit) ||
            (kind == ZMQ_SUB && zmq_setsockopt(sock_, ZMQ_SUBSCRIBE, "", 0)) ||
            (latest && zmq_setsockopt(sock_, ZMQ_CONFLATE, &one, sizeof one)) ||
            zmq_connect(sock_, endpoint.c_str())) {
            close();
            throw Error(503, "ZeroMQ connection unavailable");
        }
    }
    ZSocket(const ZSocket &) = delete;
    ZSocket &operator=(const ZSocket &) = delete;
    ~ZSocket() { close(); }
    void send(const string &s) {
        if (zmq_send(sock_, s.data(), s.size(), 0) < 0)
            throw Error(503, "IPC send failed");
    }
    std::optional<string> receive() {
        zmq_msg_t msg;
        zmq_msg_init(&msg);
        int n = zmq_msg_recv(&msg, sock_, 0);
        int err = zmq_errno();
        std::optional<string> data;
        if (n >= 0)
            data.emplace(static_cast<const char *>(zmq_msg_data(&msg)), static_cast<size_t>(n));
        zmq_msg_close(&msg);
        if (n < 0 && err != EAGAIN && err != EINTR)
            throw Error(503, "ZeroMQ receive failed");
        return data;
    }
};
} // namespace g1::legacy
