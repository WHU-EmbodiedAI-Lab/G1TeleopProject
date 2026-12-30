// Offline protocol regressions adapted from bridge/test_server.py.
// Every listener uses an ephemeral port and synthetic credentials.
#include "g1/http.hpp"
#include <atomic>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <limits>
#include <netinet/in.h>
#include <stdexcept>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {
using namespace std::chrono_literals;
using Json = nlohmann::json;
using g1::HttpServer;
using std::string;
const string mac(64, 'm'), api(64, 'a');
const string base = "GET /v1/status HTTP/1.1\r\nHost: 127.0.0.1:18765\r\n";
const string header = "X-G1-Api-Traffic: ";
#define CHECK(v)                                                                                             \
    do {                                                                                                     \
        if (!(v))                                                                                            \
            throw std::runtime_error("HTTP test failed at line " + std::to_string(__LINE__));                \
    } while (false)

template <class Fn> void fails(Fn &&fn) {
    try {
        fn();
    } catch (const std::exception &) {
        return;
    }
    throw std::runtime_error("expected an exception");
}
struct Peer {
    int fd;
    explicit Peer(uint16_t port) : fd(::socket(AF_INET, SOCK_STREAM, 0)) {
        CHECK(fd >= 0);
        timeval timeout{3, 0};
        CHECK(!setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
        CHECK(!setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout));
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_port = htons(port);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        CHECK(!connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof address));
    }
    Peer(const Peer &) = delete;
    Peer &operator=(const Peer &) = delete;
    ~Peer() { close(fd); }
    void writeAll(std::string_view data) {
        while (!data.empty()) {
            auto n = send(fd, data.data(), data.size(), 0);
            CHECK(n > 0);
            data.remove_prefix(static_cast<size_t>(n));
        }
    }
    string readAll() {
        string result;
        char data[8192];
        for (;;) {
            auto n = recv(fd, data, sizeof data, 0);
            if (n == 0 || (n < 0 && errno == ECONNRESET))
                return result;
            CHECK(n > 0);
            result.append(data, static_cast<size_t>(n));
        }
    }
};
string get(const string &token, const string &path = "/v1/status") {
    return "GET " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer " + token + "\r\n\r\n";
}
string post(const string &token, const string &path, const string &body = "{}") {
    return "POST " + path + " HTTP/1.1\r\nHost: 127.0.0.1:12345\r\nAuthorization: Bearer " + token +
           "\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: " +
           std::to_string(body.size()) + "\r\n\r\n" + body;
}
string query(uint16_t port, const string &req, int expected = 200) {
    Peer peer(port);
    peer.writeAll(req);
    auto raw = peer.readAll();
    if (raw.find("HTTP/1.1 " + std::to_string(expected) + " ") != 0)
        throw std::runtime_error("Expected HTTP " + std::to_string(expected) + ", got " + raw.substr(0, 32));
    CHECK(raw.find("Cache-Control: no-store\r\n") != string::npos);
    CHECK(raw.find("Connection: close\r\n") != string::npos);
    CHECK(raw.find("Access-Control-Allow-Origin") == string::npos);
    auto i = raw.find("\r\n\r\n");
    CHECK(i != string::npos);
    CHECK(raw.find("Content-Length: " + std::to_string(raw.size() - i - 4) + "\r\n") != string::npos);
    return raw;
}
Json decodeReply(const string &response) {
    return Json::parse(response.substr(response.find("\r\n\r\n") + 4));
}
string stats(uint16_t port) {
    auto wire = query(port, get(mac));
    auto start = wire.find(header);
    CHECK(start != string::npos);
    start += header.size();
    return wire.substr(start, wire.find("\r\n", start) - start);
}
HttpServer::Response echo(const string &role, const string &action, const Json &body) {
    return {200, {{"role", role}, {"action", action}, {"body", body}}};
}
void credentials() {
    fails([] { HttpServer s(mac, mac, echo, 0); });
    fails([] { HttpServer s("", api, echo, 0); });
    fails([] { HttpServer s(string(129, 'm'), api, echo, 0); });
    char tmp[] = "/tmp/g1-http-test-XXXXXX";
    auto p = mkdtemp(tmp);
    CHECK(p);
    std::filesystem::path dir(p);
    auto a = dir / "api.token", m = dir / "mac.token";
    auto rejected = [&] { fails([&] { g1::load_tokens(p); }); };
    rejected();
    std::ofstream(m) << mac << '\n';
    std::ofstream(a) << api;
    CHECK(!chmod(m.c_str(), 0400) && !chmod(a.c_str(), 0600));
    CHECK(g1::load_tokens(p) == std::make_pair(mac, api));
    CHECK(!chmod(a.c_str(), 0644));
    rejected();
    CHECK(!chmod(a.c_str(), 0600));
    std::ofstream(a) << mac;
    rejected();
    std::filesystem::remove(a);
    std::filesystem::create_symlink(m, a);
    rejected();
    std::filesystem::remove(a);
    std::ofstream(a) << api;
    CHECK(!chmod(a.c_str(), 0600));
    std::filesystem::create_hard_link(a, dir / "alias");
    rejected();
    std::filesystem::remove(dir / "alias");
    CHECK(!chmod(dir.c_str(), 0755));
    rejected();
    std::filesystem::remove_all(dir);
}
void routesAndLimits() {
    std::atomic<int> calls{0};
    HttpServer server(
        mac, api,
        [&](auto &r, auto &op, auto &body) {
            ++calls;
            return echo(r, op, body);
        },
        0);
    server.start();
    auto port = server.port();
    CHECK(port > 0);
    fails([&] { server.start(); });
    for (const auto &token : {mac, api}) {
        auto reply = decodeReply(query(port, get(token)));
        CHECK(reply["role"] == (token == mac ? "mac" : "api"));
        CHECK(reply["action"] == "status" && reply["body"] == Json::object());
    }
    for (const string action :
         {"supervise", "heartbeat", "mode", "stop", "reset", "restart", "release", "target"}) {
        bool target = action == "target";
        const string path = (target ? "/v1/api/" : "/v1/mac/") + action;
        auto good = decodeReply(query(port, post(target ? api : mac, path, R"({"epoch":11})")));
        CHECK(good["action"] == action && good["body"]["epoch"] == 11);
        query(port, post(target ? mac : api, path), 403);
    }
    CHECK(calls == 10);
    const string observation = "/v2/n17/observation", prediction = "/v2/n17/prediction";
    CHECK(decodeReply(query(port, get(api, observation)))["action"] == "n17_observation");
    query(port, get(mac, observation), 403);
    query(port, post(mac, prediction), 403);
    string chunk = R"({"value":"示例"})";
    chunk.resize(65536, ' ');
    CHECK(decodeReply(query(port, post(api, prediction, chunk)))["action"] == "n17_prediction");
    query(port, post(mac, "/v2/n17/target"), 403);
    CHECK(decodeReply(query(port, post(api, "/v2/n17/target", chunk)))["action"] == "n17_target");
    const auto h = "POST " + prediction + " HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer " + api;
    query(port, h + "\r\nContent-Length: 65537\r\n\r\n", 413);
    query(port, post(api, "/v1/api/target", chunk.substr(0, 8192)));
    query(port, post(api, "/v1/api/target", chunk.substr(0, 8193)), 413);
    CHECK(calls == 14);
    const string service_restart = "/v1/mac/service-restart";
    CHECK(decodeReply(query(port, post(mac, service_restart)))["action"] == "service_restart");
    query(port, post(api, service_restart), 403);
    query(port, get(mac, service_restart), 405);
    for (const string op : {"target", "deepseek"}) {
        const auto path = "/v1/manual/" + op;
        CHECK(decodeReply(query(port, post(api, path)))["action"] == "manual_" + op);
        query(port, post(mac, path), 403);
    }
    server.stop();
    server.stop();
    fails([&] { server.start(); });
}
void malformed() {
    std::atomic<int> calls{0};
    HttpServer server(
        mac, api,
        [&](auto &r, auto &op, auto &body) {
            ++calls;
            return echo(r, op, body);
        },
        0);
    server.start();
    auto p = server.port();
    CHECK(query(p, base + "\r\n", 401).find("WWW-Authenticate: Bearer\r\n") != string::npos);
    query(p, get(string(64, 'x')), 401);
    query(p, get(mac, "/other"), 404);
    query(p, get(mac, "/v1/status?x=1"), 400);
    query(p, get(mac, "/v1/mac/stop"), 405);
    query(p, get(mac) + "x", 400);
    for (const string host : {"localhost", "127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:+80"})
        query(p, "GET /v1/status HTTP/1.1\r\nHost: " + host + "\r\n\r\n", 400);
    const auto hdr = "POST /v1/mac/stop HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer " + mac + "\r\n";
    query(p, hdr + "\r\n", 411);
    query(p, hdr + "Content-Length: 2\r\n\r\n{}", 415);
    query(p, hdr + "Extra: " + string(8200, 'z') + "\r\n\r\n", 431);
    for (const string field :
         {"Content-Length: -2", "Content-Length: 2\r\nCONTENT-LENGTH: 2", "Host: 127.0.0.1",
          "Authorization: Bearer unknown", "Origin: null", "Expect: 100-continue",
          "Transfer-Encoding: chunked", "X-Forwarded-For: localhost", "Foo:\tbar"})
        query(p, hdr + field + "\r\n\r\n", 400);
    for (const auto &body :
         std::vector<string>{"[]", "null", "", "{", R"({"x":NaN})", R"({"x":1e999})", R"({"x":-Infinity})",
                             R"({"x":1,"x":2})", R"({"x":{"y":1,"\u0079":2}})", R"({"x":"\ud800"})",
                             "{\"x\":\"\xff\"}", "{\"x\":" + string(100, '9') + "}",
                             "{\"x\":" + string(1100, '[') + "1" + string(1100, ']') + "}", "\xef\xbb\xbf{}",
                             string("{}\0", 3)}) {
        auto reply = decodeReply(query(p, post(api, "/v1/api/target", body), 400));
        CHECK(reply["error"] == "invalid_json");
    }
    CHECK(!calls);
}
void backendErrorsAndSizes() {
    HttpServer server(
        mac, api,
        [](const string &, const string &action, const Json &body) -> HttpServer::Response {
            if (action == "n17_observation")
                return {200, {{"image", string(220000, 'x')}}};
            auto test = body.at("case");
            if (test == 1)
                throw std::runtime_error(mac);
            if (test == 2)
                return {200, {{"q", std::numeric_limits<double>::quiet_NaN()}}};
            if (test == 3)
                return {200, {{"q", string(70000, 'x')}}};
            if (test == 4)
                return {409, {{"error", "unsafe text"}}};
            if (test == 5)
                return {200, Json::array()};
            return {409, {{"error", "epoch_conflict"}}};
        },
        0);
    server.start();
    auto p = server.port();
    CHECK(decodeReply(query(p, get(api, "/v2/n17/observation")))["image"].get<string>().size() == 220000);
    for (int i = 1; i <= 6; ++i) {
        auto raw = query(p, post(mac, "/v1/mac/stop", Json{{"case", i}}.dump()), i == 6 ? 409 : 500);
        CHECK(raw.find(mac) == string::npos && raw.find(header) == string::npos);
        CHECK(decodeReply(raw)["error"] == (i == 6 ? "epoch_conflict" : "internal_error"));
    }
}
void traffic() {
    HttpServer server(mac, api, echo, 0);
    server.start();
    auto p = server.port();
    auto first = stats(p);
    auto prefix = first.substr(0, 16);
    CHECK(first == prefix + ",0,0,0");
    query(p, post(mac, "/v1/mac/stop"));
    query(p, get(string(64, 'b')), 401);
    CHECK(stats(p) == first);
    size_t in = 0, out = 0, count = 0;
    auto expected = [&] {
        return prefix + "," + std::to_string(in) + "," + std::to_string(out) + "," + std::to_string(count);
    };
    for (const auto &[req, code] : std::vector<std::pair<string, int>>{
             {get(api), 200},
             {post(api, "/v1/api/target", R"({"text":"示例"})" + string(8100, ' ')), 200},
             {post(api, "/v1/api/target", "{"), 400},
             {post(api, "/v1/mac/stop"), 403},
             {get(api, "/other"), 404}}) {
        auto raw = query(p, req, code);
        CHECK(raw.find(header) == string::npos);
        in += req.size();
        out += raw.size();
        ++count;
        CHECK(stats(p) == expected());
    }
    Peer shortBody(p);
    string req = post(api, "/v1/api/target");
    req.pop_back();
    shortBody.writeAll(req);
    CHECK(!shutdown(shortBody.fd, SHUT_WR));
    auto answer = shortBody.readAll();
    CHECK(decodeReply(answer)["error"] == "incomplete_request");
    in += req.size();
    out += answer.size();
    ++count;
    CHECK(stats(p) == expected());
    std::vector<std::future<size_t>> work;
    for (int i = 0; i < 6; ++i)
        work.emplace_back(std::async(std::launch::async, [p] {
            size_t bytes = 0;
            for (int j = 0; j < 6; ++j)
                bytes += query(p, get(api)).size();
            return bytes;
        }));
    in += 36 * get(api).size();
    count += 36;
    for (auto &job : work)
        out += job.get();
    CHECK(stats(p) == expected());
}
void connectionLimits() {
    HttpServer server(mac, api, echo, 0);
    server.start();
    auto port = server.port();
    Peer slow(port);
    slow.writeAll(base);
    query(port, post(mac, "/v1/mac/stop"));
    CHECK(slow.readAll().find(" 408 ") != string::npos);
    std::vector<std::unique_ptr<Peer>> pending;
    for (int i = 0; i < 16; ++i) {
        pending.emplace_back(std::make_unique<Peer>(port));
        pending.back()->writeAll("G");
    }
    Peer extra(port);
    CHECK(extra.readAll().empty());
    auto t = std::chrono::steady_clock::now();
    server.stop();
    CHECK(std::chrono::steady_clock::now() - t < 750ms);
}
} // namespace

int main() {
    try {
        credentials();
        routesAndLimits();
        malformed();
        backendErrorsAndSizes();
        traffic();
        connectionLimits();
        std::cout << "HTTP loopback, credentials, manual routes, strict JSON, byte counters, limits and shutdown "
                     "passed\n";
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
