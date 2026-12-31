#include "g1/net.hpp"
#include "g1/cameras.hpp"
#include "g1/vision.hpp"
#include <boost/asio.hpp>
#include <boost/asio/ssl.hpp>
#include <boost/beast.hpp>
#include <boost/beast/ssl.hpp>
#include <boost/beast/websocket/ssl.hpp>
#include <zmq.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <iostream>
#include <fstream>
#include <map>
#include <set>
#include <thread>
#include <utility>
namespace g1 {
namespace {
namespace net = boost::asio;
namespace ssl = net::ssl;
namespace beast = boost::beast;
namespace http = beast::http;
namespace ws = beast::websocket;
using TCP = net::ip::tcp;
using Error = boost::system::error_code;
using namespace std::chrono_literals;
using Request = http::request_parser<http::empty_body>;
using Response = http::response<http::string_body>;
void answer(Response &out, int code, const Json &body) {
    out.version(11);
    out.result(code);
    out.set(http::field::content_type, "application/json; charset=utf-8");
    out.set(http::field::cache_control, "no-store");
    out.keep_alive(false);
    out.body() = body.dump();
    out.prepare_payload();
}
Json headers(const Request &p) {
    auto h = Json::object();
    for (auto &entry : p.get()) {
        auto k = std::string(entry.name_string());
        for (char &c : k)
            c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (h.contains(k))
            throw std::invalid_argument("duplicate_header");
        h[k] = std::string(entry.value());
    }
    return h;
}
struct Plain : std::enable_shared_from_this<Plain> {
    beast::tcp_stream stream;
    beast::flat_buffer buffer{8192};
    Request req;
    Response response;
    Routes &routes;
    Plain(TCP::socket s, Routes &r) : stream(std::move(s)), routes(r) {}
    void start() {
        req.body_limit(0);
        req.header_limit(8192);
        stream.expires_after(2s);
        http::async_read(stream, buffer, req, [self = shared_from_this()](Error ec, size_t) {
            if (ec)
                return;
            try {
                if (self->buffer.size())
                    throw std::invalid_argument("bad length");
                auto &r = self->req.get();
                auto peer = self->stream.socket().remote_endpoint().address().to_string();
                auto [code, body] = self->routes.launcher(std::string(r.method_string()),
                                                          std::string(r.target()), peer, headers(self->req));
                answer(self->response, code, body);
            } catch (...) {
                answer(self->response, 400, {{"ok", false}});
            }
            http::async_write(self->stream, self->response, [self](Error, size_t) {});
        });
    }
};
struct Secure;
struct Hub {
    Routes routes;
    std::string token, vision_ip;
    // A wrist preview must not take the headset's front camera slot.
    std::map<std::string, unsigned> previews{{"front", 0}, {"left", 0}, {"right", 0}};
    unsigned recorders = 0;
    std::weak_ptr<Secure> tracking;
    std::uint64_t next_tracking = 0, accepted_tracking = 0;
    size_t connections = 0;
};
struct Secure : std::enable_shared_from_this<Secure> {
    ws::stream<beast::ssl_stream<beast::tcp_stream>> socket;
    net::steady_timer timer;
    beast::flat_buffer buffer{131072};
    Request request;
    Response response;
    Hub &hub;
    bool camera, admitted = false, writing = false, dead = false, local_record = false;
    CameraAck ack;
    CameraRequest profile{};
    AdaptivePreview adaptive;
    std::string notice;
    std::shared_ptr<const Bytes> jpeg;
    using Clock = std::chrono::steady_clock;
    Clock::time_point next_frame{}, offline_at{};
    std::array<Clock::time_point, 2> sent{};
    unsigned oldest = 0;
    unsigned credits() const { return profile.fps >= 30 ? 2 : 1; }
    Clock::time_point ack_deadline() const { return sent[oldest] + 4s; }
    std::uint64_t generation = 0, tracking_id = 0;
    double previous = -INFINITY;
    unsigned &camera_connections() {
        return local_record ? hub.recorders : hub.previews.at(profile.name);
    }
    Secure(TCP::socket s, ssl::context &ctx, Hub &h, bool usb)
        : socket(std::move(s), ctx), timer(socket.get_executor()), hub(h), camera(usb) {
        ++hub.connections;
        if (!camera)
            tracking_id = ++hub.next_tracking;
    }
    ~Secure() {
        if (admitted) {
            if (camera)
                --camera_connections();
            else if (hub.accepted_tracking == tracking_id)
                try {
                    hub.routes.event(nullptr);
                } catch (...) {
                }
        }
        --hub.connections;
    }
    // The single io_context thread serializes socket ownership. A late TLS
    // handshake must not displace a newer, already admitted headset.
    bool claim_tracking() {
        if (tracking_id <= hub.accepted_tracking)
            return false;
        if (auto previous = hub.tracking.lock()) {
            // Never let a second successful upgrade evict a driving or
            // paused mode owner. A refused socket must not send a disconnect
            // event or deliver a single pose to the current session.
            if (!hub.routes.try_replace_tracking())
                return false;
            previous->admitted = false;
            previous->finish();
        }
        hub.accepted_tracking = tracking_id;
        hub.tracking = shared_from_this();
        admitted = true;
        return true;
    }
    void finish() {
        if (dead)
            return;
        dead = true;
        ++generation;
        timer.cancel();
        Error ec;
        beast::get_lowest_layer(socket).socket().close(ec);
    }
    void start() {
        beast::get_lowest_layer(socket).expires_after(4s);
        socket.next_layer().async_handshake(ssl::stream_base::server, [s = shared_from_this()](Error ec) {
            if (ec)
                return;
            s->request.body_limit(0);
            s->request.header_limit(8192);
            http::async_read(s->socket.next_layer(), s->buffer, s->request, [s](Error err, size_t) {
                if (err)
                    return;
                try {
                    s->open();
                } catch (...) {
                    s->finish();
                }
            });
        });
    }
    void reject(int code) {
        Json body = {{"ok", code == 200}};
        if (code == 200) {
            body["active"] = Json::array();
            for (const auto &[name, count] : hub.previews)
                if (count || (name == "front" && hub.recorders))
                    body["active"].push_back(name);
        }
        answer(response, code, body);
        http::async_write(socket.next_layer(), response,
                          [s = shared_from_this()](Error, size_t) { s->finish(); });
    }
    void open() {
        auto &r = request.get();
        if (buffer.size() || r.method() != http::verb::get)
            return reject(400);
        Json h = headers(request);
        auto peer = beast::get_lowest_layer(socket).socket().remote_endpoint().address();
        if (camera) {
            auto auth = camera_request(std::string(r.target()), h.value("authorization", ""), hub.token,
                                       peer.is_loopback());
            if (auth.status != 200 || auth.name.empty())
                return reject(auth.status);
            if (auth.quality != PreviewQuality::legacy && !hub.routes.preview)
                return reject(400);
            profile = auth;
            if (credits() > 1)
                beast::get_lowest_layer(socket).socket().set_option(TCP::no_delay(true));
            local_record = auth.local_record;
        } else if (peer.to_string() != hub.vision_ip) {
            return reject(403);
        }
        if (!ws::is_upgrade(r))
            return reject(400);
        bool busy = camera && camera_connections() >= (local_record ? 1u : 2u);
        if (camera && !busy) {
            ++camera_connections();
            admitted = true;
        }
        if (!camera && h.value("x-g1-hands", "") == "xyz32-v1") {
            socket.set_option(ws::stream_base::decorator(
                [](ws::response_type &response) { response.set("X-G1-Hands", "xyz32-v1"); }));
        }
        socket.set_option(ws::stream_base::timeout::suggested(beast::role_type::server));
        socket.read_message_max(camera ? 64 : 131072);
        beast::get_lowest_layer(socket).expires_never();
        socket.async_accept(r, [s = shared_from_this(), busy](Error ec) {
            if (ec)
                return;
            try {
                if (busy)
                    return s->message("busy");
                // Do not evict an existing controller on a failed HTTP upgrade.
                if (!s->camera && !s->claim_tracking())
                    return s->message("busy");
                s->receive();
                if (s->camera)
                    s->resume();
            } catch (...) {
                s->finish();
            }
        });
    }
    // One timer per connection. A superseded callback must not close a new write after an early ACK.
    void later(Clock::time_point when, void (Secure::*handler)()) {
        auto current = ++generation;
        timer.expires_at(when);
        timer.async_wait([s = shared_from_this(), current, handler](Error ec) {
            if (ec || s->dead || current != s->generation)
                return;
            try {
                (s.get()->*handler)();
            } catch (...) {
                s->finish();
            }
        });
    }
    void message(const std::string &text) {
        notice = text;
        socket.text(true);
        later(Clock::now() + 1s, &Secure::finish);
        socket.async_write(net::buffer(notice), [s = shared_from_this()](Error, size_t) { s->finish(); });
    }
    void receive() {
        socket.async_read(buffer, [s = shared_from_this()](Error ec, size_t n) {
            if (ec || s->dead || (!s->camera && s->tracking_id != s->hub.accepted_tracking))
                return s->finish();
            try {
                Bytes data(n);
                net::buffer_copy(net::buffer(data), s->buffer.data());
                s->buffer.consume(n);
                if (s->camera) {
                    if (!s->socket.got_text() || !s->ack.receive(std::string(data.begin(), data.end())))
                        return s->finish();
                    if (s->profile.automatic)
                        s->adaptive.sample(s->profile.fps,
                            std::chrono::duration<double>(Clock::now() - s->sent[s->oldest]).count());
                    s->oldest ^= 1;
                    s->resume();
                } else if (s->socket.got_binary()) {
                    s->hub.routes.event(parse_vuer(data));
                }
                s->receive();
            } catch (...) {
                s->finish();
            }
        });
    }
    void resume() {
        if (dead || writing || !notice.empty())
            return;
        if (ack.in_flight() >= credits())
            return later(ack_deadline(), &Secure::timeout);
        offline_at = Clock::now() + 4s;
        later(std::max(Clock::now(), next_frame), &Secure::send);
    }
    void timeout() {
        if (writing)
            return finish();
        message("timeout");
    }
    void send() {
        auto now = Clock::now();
        if (ack.in_flight() && now >= ack_deadline())
            return timeout();
        if (now >= offline_at)
            return message("offline");
        const auto quality = profile.automatic ? adaptive.quality() : profile.quality;
        const bool legacy = quality == PreviewQuality::legacy;
        auto image = legacy ? hub.routes.frame(profile.name)
                            : hub.routes.preview(profile.name, profile.fps, quality);
        if (!image.jpeg || image.jpeg->empty() || image.jpeg->size() > preview_budget(quality) ||
            image.stamp <= previous || !fresh(monotonic(), image.stamp, legacy ? 1. : .20))
            return later(now + (credits() == 1 ? 15ms : 2ms), &Secure::send);
        if (!ack.take(credits()))
            return finish();
        sent[(oldest + ack.in_flight() - 1) % 2] = now;
        previous = image.stamp;
        // Never queue JPEGs for a slow link. Sample the latest capture when credit is available.
        jpeg = std::move(image.jpeg);
        writing = true;
        const auto step = std::chrono::duration_cast<Clock::duration>(1s) / profile.fps;
        // Small timer jitter should not drift the entire cadence. Do not catch up after a stall.
        if (credits() == 1 || next_frame < now - step / 4)
            next_frame = now;
        next_frame += step;
        later(ack_deadline(), &Secure::timeout);
        socket.binary(true);
        socket.async_write(net::buffer(*jpeg), [s = shared_from_this()](Error ec, size_t) {
            s->writing = false;
            s->jpeg.reset();
            if (ec || s->dead)
                return s->finish();
            s->resume();
        });
    }
};
struct IPC {
    void *ctx = zmq_ctx_new();
    void *pub = zmq_socket(ctx, ZMQ_PUB);
    void *rep = zmq_socket(ctx, ZMQ_REP);
    std::atomic<bool> running{true};
    std::thread worker;
    void start(const Json &cfg, Routes &routes) {
        int zero = 0;
        int64_t max = 8192;
        zmq_setsockopt(pub, ZMQ_LINGER, &zero, sizeof zero);
        zmq_setsockopt(rep, ZMQ_LINGER, &zero, sizeof zero);
        zmq_setsockopt(rep, ZMQ_MAXMSGSIZE, &max, sizeof max);
        auto a = cfg.value("ipc_data", "ipc://@xr_teleoperate_data.ipc");
        auto b = cfg.value("ipc_hb", "ipc://@xr_teleoperate_hb.ipc");
        if (a.find("ipc://") != 0 || b.find("ipc://") != 0 || zmq_bind(rep, a.c_str()) ||
            zmq_bind(pub, b.c_str()))
            throw std::runtime_error("ipc_bind_failed");
        worker = std::thread([this, &routes] {
            double next = 0;
            while (running) {
                try {
                    if (monotonic() >= next) {
                        auto data = routes.heartbeat().dump();
                        zmq_send(pub, data.data(), data.size(), ZMQ_DONTWAIT);
                        next = monotonic() + .1;
                    }
                    zmq_pollitem_t p{rep, 0, ZMQ_POLLIN, 0};
                    if (zmq_poll(&p, 1, 20) <= 0)
                        continue;
                    char buf[8192];
                    int n = zmq_recv(rep, buf, sizeof buf, 0);
                    Json reply = {{"repid", 0}, {"status", "error"}, {"msg", "reqid not provided"}};
                    if (n > 0 && n <= 8192) {
                        const auto msg = Json::parse(buf, buf + n, nullptr, false);
                        if (msg.is_object() && msg.contains("reqid") && !msg["reqid"].is_null()) {
                            reply["repid"] = msg["reqid"];
                            reply["msg"] = "cmd not provided";
                            if (msg.contains("cmd") && msg["cmd"].is_string()) {
                                auto res = routes.command(msg.at("cmd"));
                                reply["status"] = res.value("ok", false) ? "ok" : "error";
                                reply["msg"] = res.value("msg", "error");
                            }
                        }
                    }
                    auto result = reply.dump();
                    zmq_send(rep, result.data(), result.size(), 0);
                } catch (...) {
                    const std::string fail = R"({"repid":1,"status":"error","msg":"error"})";
                    zmq_send(rep, fail.data(), fail.size(), ZMQ_DONTWAIT);
                }
            }
        });
    }
    ~IPC() {
        running = false;
        if (worker.joinable())
            worker.join();
        zmq_close(pub);
        zmq_close(rep);
        zmq_ctx_term(ctx);
    }
};
void certificate(ssl::context &tls, const std::string &cert, const std::string &key) {
    if (SSL_CTX_set_min_proto_version(tls.native_handle(), TLS1_2_VERSION) != 1)
        throw std::runtime_error("tls_config");
    tls.use_certificate_chain_file(cert);
    tls.use_private_key_file(key, ssl::context::pem);
    if (SSL_CTX_check_private_key(tls.native_handle()) != 1)
        throw std::runtime_error("tls_key");
}
std::string credentials(const Json &c, ssl::context &vuer, ssl::context &usb) {
    std::string token_value;
    auto dir = c.at("usb_dir").get<std::string>();
    std::ifstream token(dir + "/token");
    token >> token_value;
    std::string extra;
    if (token_value.size() != 64 ||
        token_value.find_first_not_of("0123456789abcdefABCDEF") != std::string::npos || (token >> extra))
        throw std::runtime_error("usb_pairing_missing");
    certificate(vuer, c.at("vuer_cert"), c.at("vuer_key"));
    certificate(usb, dir + "/cert.pem", dir + "/key.pem");

    return token_value;
}
void check_endpoints(const Json &c) {
    std::set<int> ports{8765};
    for (const auto &[name, fallback] :
         {std::pair{"launcher_port", 8099}, std::pair{"vuer_port", 8012}, std::pair{"usb_port", 8102}}) {
        const Json port = c.contains(name) ? c.at(name) : Json(fallback);
        if (!port.is_number_integer() || port < 1 || port > 65535 || !ports.insert(port.get<int>()).second)
            throw std::runtime_error("invalid_or_duplicate_port");
    }
    if (c.value("ipc", true)) {
        auto data = c.value("ipc_data", "ipc://@xr_teleoperate_data.ipc");
        auto hb = c.value("ipc_hb", "ipc://@xr_teleoperate_hb.ipc");
        auto valid = [](const std::string &uri) {
            return uri.find("ipc://") == 0 && uri.size() > 6 && uri != "ipc://@" &&
                   uri.find('\0') == std::string::npos;
        };
        if (!valid(data) || !valid(hb) || data == hb)
            throw std::runtime_error("invalid_ipc_address");
    }
}
} // namespace
void Network::check(const Json &c) {
    check_endpoints(c);
    ssl::context vuer(ssl::context::tls_server), usb(ssl::context::tls_server);
    credentials(c, vuer, usb);
    net::ip::make_address_v4(c.at("bind").get<std::string>());
}
struct Network::Impl {
    Hub hub;
    ssl::context vuer{ssl::context::tls_server}, usb{ssl::context::tls_server};
    net::io_context io;
    std::vector<std::unique_ptr<TCP::acceptor>> listeners;
    IPC ipc;
    std::thread loop;
    void accept(TCP::acceptor &a, int kind) {
        a.async_accept([this, &a, kind](Error ec, TCP::socket s) {
            if (!ec)
                try {
                    if (!kind)
                        std::make_shared<Plain>(std::move(s), hub.routes)->start();
                    else if (hub.connections < 24)
                        std::make_shared<Secure>(std::move(s), kind == 1 ? vuer : usb, hub, kind == 2)
                            ->start();
                } catch (...) {
                }
            if (a.is_open())
                accept(a, kind);
        });
    }
    Impl(const Json &c, Routes r) {
        check_endpoints(c);
        hub.routes = std::move(r);
        hub.vision_ip = c.at("vision_ip");
        hub.token = credentials(c, vuer, usb);
        auto addr = net::ip::make_address_v4(c.at("bind").get<std::string>());
        auto listen = [&](int port, int kind) {
            if (port < 1 || port > 65535)
                throw std::runtime_error("invalid_port");
            listeners.push_back(std::make_unique<TCP::acceptor>(io, TCP::endpoint(addr, port)));
            accept(*listeners.back(), kind);
        };
        listen(c.value("launcher_port", 8099), 0);
        listen(c.value("vuer_port", 8012), 1);
        listen(c.value("usb_port", 8102), 2);
        if (c.value("ipc", true))
            ipc.start(c, hub.routes);
        loop = std::thread([this] { io.run(); });
    }
    ~Impl() {
        io.stop();
        if (loop.joinable())
            loop.join();
    }
};
Network::Network(const Json &c, Routes routes) : impl(std::make_unique<Impl>(c, std::move(routes))) {}
Network::~Network() = default;
} // namespace g1
