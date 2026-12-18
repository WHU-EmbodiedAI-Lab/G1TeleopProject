#include "legacy.hpp"
#include <boost/asio.hpp>
#include <boost/beast/core.hpp>
#include <boost/beast/http.hpp>
#include <iostream>
#include <mutex>
#include <thread>

namespace g1::legacy {
namespace {
namespace asio = boost::asio;
namespace http = boost::beast::http;
using tcp = asio::ip::tcp;
using Socket = tcp::socket;
using Err = boost::system::error_code;
Reply route(Socket &socket, Service &service, const string &credentials, bool isPanel) {
    boost::beast::flat_buffer buffer;
    http::request_parser<http::string_body> parser;
    parser.header_limit(16384);
    parser.body_limit(maxChunk);
    Err err;
    http::read_header(socket, buffer, parser, err);
    if (err == http::error::body_limit)
        throw Error(413, "request too large");
    if (err)
        throw Error(400, "invalid header");
    auto &msg = parser.get();
    if (msg.count(http::field::authorization) != 1 ||
        !same(string(msg[http::field::authorization]), credentials)) {
        if (isPanel)
            return Reply(Json{{"status", "error"}, {"msg", "pairing token required"}}, 401);
        throw Error(401, "invalid bearer token");
    }
    if (msg.count(http::field::transfer_encoding))
        throw Error(400, "provide Content-Length");
    auto len = parser.content_length();
    if (len && msg.method() != http::verb::put && *len > maxJson)
        throw Error(413, "request too large");
    if (!parser.is_done())
        http::read(socket, buffer, parser, err);
    if (err)
        throw Error(400, "incomplete request body");
    return service.dispatch(
        {string(msg.method_string()), string(msg.target()), std::move(msg.body()), bool(len)});
}
void serve(Socket &socket, Service &service, const string &token, bool isPanel) {
    timeval t{30, 0};
    setsockopt(socket.native_handle(), SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t);
    setsockopt(socket.native_handle(), SOL_SOCKET, SO_SNDTIMEO, &t, sizeof t);
    auto handle = [&]() -> Reply {
        try {
            return route(socket, service, token, isPanel);
        } catch (const Error &e) {
            return Reply(Json{{"error", e.what()}}, e.status);
        } catch (const std::system_error &e) {
            const auto n = e.code().value();
            return Reply(Json{{"error", "recording storage or device unavailable"}},
                         n == ENOSPC || n == EDQUOT ? 507 : 503);
        } catch (...) {
            return Reply(Json{{"error", "capture failed; check session manifest"}}, 500);
        }
    };
    auto result = handle();
    http::response<http::string_body> out{static_cast<http::status>(result.code), 11};
    out.set(http::field::content_type, result.mime);
    out.set(http::field::cache_control, "no-store");
    out.set(http::field::server, isPanel ? "G1Panel/1" : "G1Capture/1");
    out.keep_alive(false);
    out.body() = std::move(result.body);
    out.prepare_payload();
    Err err;
    http::write(socket, out, err);
    socket.shutdown(Socket::shutdown_both, err);
}
} // namespace

void loopHttp(Service &service, const string &key, const string &address, unsigned short port,
              const std::function<bool()> &quitting, bool isPanel) {
    asio::io_context io;
    tcp::acceptor listener(io, tcp::endpoint(asio::ip::make_address_v4(address), port));
    listener.non_blocking(true);
    string token = "Bearer " + key;
    std::mutex mutex;
    std::set<int> clients;
    asio::thread_pool workers(8);
    std::cout << (isPanel ? "panel " : "capture ") << listener.local_endpoint().port() << std::endl;
    auto next = mono() + 5000000000;
    while (!quitting()) {
        if (mono() >= next) {
            try {
                service.checkpoint();
            } catch (...) {
                std::cerr << "recording checkpoint failed\n";
            }
            next = mono() + 5000000000;
        }
        Err err;
        auto sock = listener.accept(err);
        if (err) {
            if (err != asio::error::would_block && err != asio::error::try_again) {
                std::cerr << "accept failed\n";
                break;
            }
            std::this_thread::sleep_for(10ms);
            continue;
        }
        std::lock_guard lock(mutex);
        if (clients.size() >= 16)
            continue;
        int fd = sock.native_handle();
        clients.insert(fd);
        asio::post(workers, [&, fd, s = std::move(sock)]() mutable {
            try {
                serve(s, service, token, isPanel);
            } catch (...) {
            }
            std::lock_guard guard(mutex);
            clients.erase(fd);
        });
    }
    {
        std::lock_guard lock(mutex);
        for (auto fd : clients)
            ::shutdown(fd, SHUT_RD);
    }
    workers.join();
}
} // namespace g1::legacy
