#include "g1/http.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <map>
#include <mutex>
#include <random>
#include <set>
#include <stdexcept>
#include <string_view>
#include <system_error>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

namespace g1 {
namespace {

using Json = nlohmann::json;
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;
using View = std::string_view;
constexpr size_t maxHeader = 8192, maxBody = 8192, maxReply = 65536, slots = 16;
struct Route {
    View path, method, role, action;
    size_t limit = maxBody;
};
constexpr Route routes[] = {
    {"/v1/status", "GET", "", "status"},
    {"/v1/manual/status", "GET", "api", "manual_status"},
    {"/v1/manual/mode", "POST", "api", "manual_mode", 1024},
    {"/v1/manual/retake", "POST", "api", "manual_retake", 1024},
    {"/v1/manual/vla", "POST", "api", "manual_vla", 1024},
    {"/v1/manual/pose", "POST", "api", "manual_pose", 1024},
    {"/v1/manual/hold", "POST", "api", "manual_hold", 1024},
    {"/v1/manual/target", "POST", "api", "manual_target", 2048},
    {"/v1/manual/joint", "POST", "api", "manual_joint", 1024},
    {"/v1/manual/deepseek", "POST", "api", "manual_deepseek", 4096},
    {"/v1/manual/move", "POST", "api", "manual_move", 1024},
    {"/v1/manual/jog", "POST", "api", "manual_jog", 512},
    {"/v1/manual/keepalive", "POST", "api", "manual_keepalive", 512},
    {"/v1/manual/stop", "POST", "api", "manual_stop", 32},
    {"/v1/manual/estop", "POST", "api", "manual_estop", 32},
    {"/v1/mac/supervise", "POST", "mac", "supervise"},
    {"/v1/mac/release", "POST", "mac", "release"},
    {"/v1/mac/heartbeat", "POST", "mac", "heartbeat"},
    {"/v1/mac/stop", "POST", "mac", "stop"},
    {"/v1/mac/resume", "POST", "mac", "resume", 256},
    {"/v1/mac/activate", "POST", "mac", "activate"},
    {"/v1/mac/record/start", "POST", "mac", "record_start", 256},
    {"/v1/mac/record/stop", "POST", "mac", "record_stop", 256},
    {"/v1/mac/record/live", "POST", "mac", "record_live", 256},
    {"/v1/mac/record/list", "POST", "mac", "record_list", 256},
    {"/v1/mac/record/read", "POST", "mac", "record_read", 512},
    {"/v1/api/move", "POST", "api", "move"},
    {"/v1/mac/reset", "POST", "mac", "reset"},
    {"/v1/mac/restart", "POST", "mac", "restart"},
    {"/v1/mac/service-restart", "POST", "mac", "service_restart", 256},
    {"/v1/mac/mode", "POST", "mac", "mode"},
    {"/v1/api/target", "POST", "api", "target"},
    {"/v2/n17/observation", "GET", "api", "n17_observation"},
    {"/v2/n17/observation12000", "GET", "api", "n17_observation12000"},
    {"/v2/n17/target", "POST", "api", "n17_target", 65536},
    {"/v2/n17/prediction", "POST", "api", "n17_prediction", 65536},
};

struct Fd {
    int fd;
    explicit Fd(int value) : fd(value) {
        if (fd < 0)
            throw std::system_error(errno, std::generic_category(), "open descriptor");
    }
    Fd(const Fd &) = delete;
    Fd &operator=(const Fd &) = delete;
    ~Fd() { reset(); }
    void reset() {
        if (fd >= 0)
            ::close(std::exchange(fd, -1));
    }
};

bool digit(char c) { return c >= '0' && c <= '9'; }
bool upper(char c) { return c >= 'A' && c <= 'Z'; }
bool alnum(char c) { return digit(c) || upper(c) || (c >= 'a' && c <= 'z'); }
std::string lowercase(View v) {
    std::string s(v);
    for (char &c : s)
        if (upper(c))
            c += 'a' - 'A';
    return s;
}
bool validToken(View s) {
    for (int i = 0; i < 2 && !s.empty() && s.back() == '='; ++i)
        s.remove_suffix(1);
    return s.size() >= 32 && s.size() <= 128 && std::all_of(s.begin(), s.end(), [](char c) {
               return alnum(c) || View("._~+/-").find(c) != View::npos;
           });
}

// Tokens have no NULs. Compare both zero-padded slots over the same full length
// for every well-formed input, without a prefix-dependent early return.
using Token = std::array<unsigned char, 130>;
Token pad(View token) {
    Token result{};
    std::copy(token.begin(), token.end(), result.begin());
    return result;
}
bool equalToken(const Token &a, const Token &b) {
    volatile unsigned int delta = 0;
    for (size_t i = 0; i < a.size(); ++i)
        delta = delta | (a[i] ^ b[i]);
    return delta == 0;
}
void validate(View mac, View api) {
    if (!validToken(mac) || !validToken(api) || equalToken(pad(mac), pad(api)))
        throw std::invalid_argument("Invalid or identical role credentials");
}

std::string readToken(int dir, const char *name) {
    Fd file(::openat(dir, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK));
    struct stat st{};
    if (::fstat(file.fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || st.st_nlink != 1 ||
        ((st.st_mode & 07777) != 0600 && (st.st_mode & 07777) != 0400) || st.st_size < 32 || st.st_size > 131)
        throw std::runtime_error("Invalid credential file or permissions");
    char value[132];
    ssize_t n;
    do {
        n = ::read(file.fd, value, sizeof value);
    } while (n < 0 && errno == EINTR);
    if (n != st.st_size)
        throw std::runtime_error("Credential read failed");
    if (value[n - 1] == '\n')
        --n;
    return std::string(value, static_cast<size_t>(n));
}

struct Reject {
    int status;
    std::string code;
    std::string diagnostic{};
};
const char *phrase(int status) {
    switch (status) {
    case 200:
        return "OK";
    case 400:
        return "Bad Request";
    case 401:
        return "Unauthorized";
    case 403:
        return "Forbidden";
    case 404:
        return "Not Found";
    case 405:
        return "Method Not Allowed";
    case 408:
        return "Request Timeout";
    case 409:
        return "Conflict";
    case 411:
        return "Length Required";
    case 413:
        return "Request Entity Too Large";
    case 415:
        return "Unsupported Media Type";
    case 422:
        return "Unprocessable Entity";
    case 429:
        return "Too Many Requests";
    case 431:
        return "Request Header Fields Too Large";
    case 503:
        return "Service Unavailable";
    case 500:
        return "Internal Server Error";
    default:
        return "Error";
    }
}

struct Request {
    std::string method, path;
    std::map<std::string, std::string> fields;
};
View take(View &input, View delim) {
    auto n = input.find(delim);
    auto prefix = input.substr(0, n);
    input.remove_prefix(n == View::npos ? input.size() : n + delim.size());
    return prefix;
}
bool validHost(View value) {
    if (value == "127.0.0.1")
        return true;
    if (value.substr(0, 10) != "127.0.0.1:")
        return false;
    value.remove_prefix(10);
    return !value.empty() && value.size() <= 5 && value.front() != '0' &&
           std::all_of(value.begin(), value.end(), digit) && (value.size() < 5 || value <= "65535");
}
Request parseHeader(View raw) {
    Request r;
    auto line = take(raw, "\r\n");
    r.method = take(line, " ");
    r.path = take(line, " ");
    if (line != "HTTP/1.1" || r.method.empty() || !std::all_of(r.method.begin(), r.method.end(), upper) ||
        r.path.size() < 2 || r.path.size() > 81 || r.path.front() != '/' ||
        !std::all_of(r.path.begin(), r.path.end(),
                     [](char c) { return alnum(c) || c == '/' || c == '-' || c == '_'; }))
        throw Reject{400, "bad_request"};
    while (!raw.empty()) {
        if (r.fields.size() >= 32)
            throw Reject{431, "headers_too_large"};
        line = take(raw, "\r\n");
        if (line.find(':') == View::npos)
            throw Reject{400, "bad_header"};
        auto name = take(line, ":");
        if (name.empty() ||
            !std::all_of(name.begin(), name.end(), [](char c) { return alnum(c) || c == '-'; }) ||
            !std::all_of(line.begin(), line.end(), [](char c) { return c >= 32 && c <= 126; }))
            throw Reject{400, "bad_header"};
        while (!line.empty() && line.front() == ' ')
            line.remove_prefix(1);
        while (!line.empty() && line.back() == ' ')
            line.remove_suffix(1);
        if (!r.fields.emplace(lowercase(name), std::string(line)).second)
            throw Reject{400, "duplicate_header"};
    }
    if (!validHost(r.fields["host"]))
        throw Reject{400, "invalid_host"};
    for (auto name : {"origin", "proxy-authorization", "forwarded", "x-forwarded-for", "upgrade",
                      "transfer-encoding", "content-encoding", "expect", "trailer"})
        if (r.fields.count(name))
            throw Reject{400, "unsupported_header"};
    return r;
}

bool isJson(View mime) {
    constexpr View prefix = "application/json";
    if (mime.substr(0, prefix.size()) != prefix)
        return false;
    mime.remove_prefix(prefix.size());
    if (mime.empty())
        return true;
    while (!mime.empty() && mime.front() == ' ')
        mime.remove_prefix(1);
    if (mime.empty() || mime.front() != ';')
        return false;
    mime.remove_prefix(1);
    while (!mime.empty() && mime.front() == ' ')
        mime.remove_prefix(1);
    return mime == "charset=utf-8";
}

// json::parse normally keeps the last duplicate and silently accepts a BOM.
// Reject both at the transport boundary, including duplicate keys in nested objects.
Json parseBody(View raw) {
    const Reject invalid{400, "invalid_json"};
    if (raw.substr(0, 3) == "\xEF\xBB\xBF" || raw.find('\0') != View::npos)
        throw invalid;
    bool quoted = false;
    size_t number = 0;
    for (size_t i = 0; i < raw.size(); ++i) {
        char c = raw[i];
        if (quoted && c == '\\') {
            ++i;
            continue;
        }
        if (c == '"')
            quoted = !quoted;
        if (!quoted && (digit(c) || View(".-+eE").find(c) != View::npos)) {
            if (++number > 64)
                throw invalid;
        } else
            number = 0;
    }
    std::vector<std::set<std::string>> keys;
    auto check = [&](int depth, Json::parse_event_t event, Json &value) {
        using Event = Json::parse_event_t;
        if (depth > 990)
            throw invalid;
        if (event == Event::object_start)
            keys.emplace_back();
        if (event == Event::key && !keys.back().insert(value.get<std::string>()).second)
            throw invalid;
        if (event == Event::object_end)
            keys.pop_back();
        return true;
    };
    try {
        Json obj = Json::parse(raw.begin(), raw.end(), check);
        if (!obj.is_object())
            throw invalid;
        return obj;
    } catch (const Json::exception &) {
        throw invalid;
    }
}

bool printable(const Json &j, int depth = 0) {
    if (depth > 990 || j.is_discarded() || j.is_binary())
        return false;
    if (j.is_number_float())
        return std::isfinite(j.get<double>());
    if (j.is_structured())
        for (const auto &child : j)
            if (!printable(child, depth + 1))
                return false;
    return true;
}

std::string encode(const HttpServer::Response &response, size_t replyLimit) {
    const auto &[code, data] = response;
    const Reject internal{500, "internal_error"};
    if (code != 200) {
        if (code < 400 || code >= 600 || !data.contains("error") || !data.at("error").is_string())
            throw internal;
        auto symbol = data.at("error").get<std::string>();
        if (symbol.empty() || symbol.size() > 64 || !std::all_of(symbol.begin(), symbol.end(), [](char c) {
                return alnum(c) || c == '_' || c == '-';
            }))
            throw internal;
        if (symbol == "target_too_far" && data.contains("selected_joint") &&
            data.at("selected_joint").is_string()) {
            const auto &joint = data.at("selected_joint").get_ref<const std::string &>();
            if (joint.size() <= 48 && joint.find_first_not_of("abcdefghijklmnopqrstuvwxyz_") == std::string::npos) {
                Json detail{{"error", symbol}, {"selected_joint", joint}};
                for (auto name : {"step", "selected_delta_rad", "limit_rad"})
                    if (data.contains(name) && data.at(name).is_number() && printable(data.at(name)))
                        detail[name] = data.at(name);
                throw Reject{code, symbol, detail.dump()};
            }
        }
        throw Reject{code, std::move(symbol)};
    }
    if (!data.is_object() || !printable(data))
        throw internal;
    auto result = data.dump(-1, ' ', true);
    if (result.size() > replyLimit)
        throw internal;
    return result;
}

struct Traffic {
    std::mutex mutex;
    std::string session;
    uint64_t incoming = 0, outgoing = 0, requests = 0;
    Traffic() {
        std::random_device rd;
        for (int i = 0; i < 16; ++i)
            session += "0123456789abcdef"[rd() & 15];
    }
    std::string header() {
        std::lock_guard lock(mutex);
        return "X-G1-Api-Traffic: " + session + "," + std::to_string(incoming) + "," +
               std::to_string(outgoing) + "," + std::to_string(requests) + "\r\n";
    }
    void received(size_t n) {
        std::lock_guard lock(mutex);
        incoming += n;
        ++requests;
    }
    void sent(size_t n) {
        std::lock_guard lock(mutex);
        outgoing += n;
    }
};

bool waitFd(int fd, short events, Clock::time_point until) {
    pollfd p{fd, events, 0};
    for (;;) {
        auto ms = std::chrono::ceil<std::chrono::milliseconds>(until - Clock::now()).count();
        if (ms <= 0)
            return false;
        int n = ::poll(&p, 1, static_cast<int>(ms));
        if (n < 0 && errno == EINTR)
            continue;
        return n > 0;
    }
}
bool sendAll(int fd, View reply) {
    auto until = Clock::now() + 500ms;
    int flags = MSG_DONTWAIT;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    while (!reply.empty()) {
        if (!waitFd(fd, POLLOUT, until))
            return false;
        auto n = ::send(fd, reply.data(), reply.size(), flags);
        if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK))
            continue;
        if (n <= 0)
            return false;
        reply.remove_prefix(static_cast<size_t>(n));
    }
    return true;
}
struct Exchange {
    int fd;
    size_t received = 0;
    Clock::time_point until = Clock::now() + 1s;
    std::string role;
    explicit Exchange(int socket) : fd(socket) {}

    void receive(std::string &out, size_t count) {
        char buffer[maxHeader];
        for (;;) {
            if (!waitFd(fd, POLLIN, until))
                throw Reject{408, "timeout"};
            auto n = ::recv(fd, buffer, std::min(sizeof buffer, count), MSG_DONTWAIT);
            if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK))
                continue;
            if (n <= 0)
                throw Reject{400, "incomplete_request"};
            received += static_cast<size_t>(n);
            out.append(buffer, static_cast<size_t>(n));
            return;
        }
    }
    void reply(Traffic &traffic, int code, const std::string &body) const {
        std::string header =
            "HTTP/1.1 " + std::to_string(code) + " " + phrase(code) +
            "\r\nContent-Type: application/json\r\nContent-Length: " + std::to_string(body.size()) +
            "\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n";
        if (code == 401)
            header += "WWW-Authenticate: Bearer\r\n";
        if (role == "api")
            traffic.received(received);
        if (role == "mac" && code == 200)
            header += traffic.header();
        auto wire = header + "\r\n" + body;
        if (sendAll(fd, wire) && role == "api")
            traffic.sent(wire.size());
    }
};

} // namespace

std::pair<std::string, std::string> load_tokens(const std::string &dir) {
    Fd root(::open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW));
    struct stat st{};
    if (::fstat(root.fd, &st) || st.st_uid != geteuid() || (st.st_mode & 07777) != 0700)
        throw std::runtime_error("Credentials require a private directory with mode 0700");
    auto mac = readToken(root.fd, "mac.token");
    auto api = readToken(root.fd, "api.token");
    validate(mac, api);
    return {std::move(mac), std::move(api)};
}

struct HttpServer::Impl {
    Token mac, api;
    Handler handle;
    Fd listener;
    std::uint16_t boundPort;
    Traffic traffic;

    std::atomic<bool> stopping{false};
    std::thread acceptor;
    std::vector<std::thread> workers;
    std::mutex mutex;
    std::condition_variable available;
    std::set<int> active;
    std::deque<int> waiting;

    Impl(View m, View a, Handler h, std::uint16_t port)
        : mac(pad(m)), api(pad(a)), handle(std::move(h)), listener(::socket(AF_INET, SOCK_STREAM, 0)) {
        if (!handle)
            throw std::invalid_argument("Missing bridge handler");
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = htons(port);
        socklen_t len = sizeof addr;
        int yes = 1, fd = listener.fd;
        if (::fcntl(fd, F_SETFD, FD_CLOEXEC) || ::fcntl(fd, F_SETFL, O_NONBLOCK) ||
            ::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes) ||
            ::bind(fd, reinterpret_cast<sockaddr *>(&addr), len) || ::listen(fd, slots) ||
            ::getsockname(fd, reinterpret_cast<sockaddr *>(&addr), &len))
            throw std::system_error(errno, std::generic_category(), "bind loopback HTTP server");
        boundPort = ntohs(addr.sin_port);
    }

    std::string authenticate(View auth) const {
        auto scheme = take(auth, " ");
        if (lowercase(scheme) != "bearer" || !validToken(auth))
            throw Reject{401, "unauthorized"};
        auto candidate = pad(auth);
        const bool isMac = equalToken(candidate, mac), isApi = equalToken(candidate, api);
        if (!(isMac | isApi))
            throw Reject{401, "unauthorized"};
        return isMac ? "mac" : "api";
    }

    std::string dispatch(Exchange &x) {
        std::string packet;
        size_t split;
        while ((split = packet.find("\r\n\r\n")) == std::string::npos) {
            if (packet.size() == maxHeader)
                throw Reject{431, "headers_too_large"};
            x.receive(packet, maxHeader - packet.size());
        }
        auto request = parseHeader(View(packet).substr(0, split));
        auto &fields = request.fields;
        x.role = authenticate(fields["authorization"]);
        auto route = std::find_if(std::begin(routes), std::end(routes),
                                  [&](auto &r) { return request.path == r.path; });
        if (route == std::end(routes))
            throw Reject{404, "not_found"};
        if (!route->role.empty() && route->role != x.role)
            throw Reject{403, "forbidden"};
        if (request.method != route->method)
            throw Reject{405, "method_not_allowed"};
        size_t size = 0;
        if (fields.count("content-length")) {
            const auto &length = fields.at("content-length");
            if (length.empty() || length.size() > 10 || !std::all_of(length.begin(), length.end(), digit))
                throw Reject{400, "bad_length"};
            auto n = std::stoull(length);
            if (n > route->limit)
                throw Reject{413, "body_too_large"};
            size = static_cast<size_t>(n);
        } else if (request.method == "POST")
            throw Reject{411, "length_required"};
        auto payload = packet.substr(split + 4);
        if (payload.size() > size || (request.method == "GET" && size))
            throw Reject{400, "bad_length"};
        Json body = Json::object();
        if (request.method == "POST") {
            if (!isJson(lowercase(fields["content-type"])))
                throw Reject{415, "json_required"};
            while (payload.size() < size)
                x.receive(payload, size - payload.size());
            body = parseBody(payload);
        }
        if (Clock::now() > x.until)
            throw Reject{408, "timeout"};
        if (stopping)
            throw Reject{503, "stopping"};
        const size_t replyLimit = route->action == "n17_observation12000" ? 24u * 1024 * 1024 :
                                  route->action == "n17_observation" ? 8u * 1024 * 1024 :
                                  route->action == "record_read" ? 1024u * 1024 : maxReply;
        return encode(handle(x.role, std::string(route->action), body), replyLimit);
    }

    void process(int fd) {
        Exchange x(fd);
        int code = 200;
        std::string body;
        try {
            body = dispatch(x);
        } catch (const Reject &e) {
            code = e.status;
            body = e.diagnostic.empty() ? "{\"error\": \"" + e.code + "\"}" : e.diagnostic;
        } catch (...) {
            // Never expose the request, credentials or a backend exception.
            code = 500;
            body = R"({"error":"internal_error"})";
        }
        x.reply(traffic, code, body);
    }

    void acceptLoop() {
        while (!stopping) {
            if (!waitFd(listener.fd, POLLIN, Clock::now() + 50ms))
                continue;
            int fd = ::accept(listener.fd, nullptr, nullptr);
            if (fd < 0) {
                if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)
                    std::this_thread::sleep_for(10ms);
                continue;
            }
#ifdef SO_NOSIGPIPE
            int yes = 1;
            if (::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes)) {
                ::close(fd);
                continue;
            }
#endif
            if (::fcntl(fd, F_SETFD, FD_CLOEXEC)) {
                ::close(fd);
                continue;
            }
            std::lock_guard lock(mutex);
            if (stopping || active.size() >= slots) {
                ::shutdown(fd, SHUT_RDWR);
                ::close(fd);
                continue;
            }
            active.insert(fd);
            waiting.push_back(fd);
            available.notify_one();
        }
    }

    void work() {
        for (;;) {
            int fd;
            {
                std::unique_lock lock(mutex);
                available.wait(lock, [this] { return stopping || !waiting.empty(); });
                if (waiting.empty())
                    return;
                fd = waiting.front();
                waiting.pop_front();
            }
            if (!stopping) {
                try {
                    process(fd);
                } catch (...) { /* isolate a failed connection */
                }
            }
            std::lock_guard lock(mutex);
            active.erase(fd);
            ::close(fd);
        }
    }

    void stop() {
        {
            std::lock_guard lock(mutex);
            stopping = true;
            // Wake pending readers immediately. Bounded writes can still drain.
            for (int fd : active)
                ::shutdown(fd, SHUT_RD);
        }
        available.notify_all();
        if (acceptor.joinable())
            acceptor.join();
        listener.reset();
        for (auto &thread : workers)
            if (thread.joinable())
                thread.join();
    }
};

HttpServer::HttpServer(std::string mac, std::string api, Handler h, std::uint16_t port) {
    validate(mac, api);
    impl_ = std::make_unique<Impl>(mac, api, std::move(h), port);
}
HttpServer::~HttpServer() { stop(); }
HttpServer &HttpServer::start() {
    auto &s = *impl_;
    if (s.acceptor.joinable() || s.stopping)
        throw std::logic_error("HttpServer is single use");
    try {
        for (size_t i = 0; i < slots; ++i)
            s.workers.emplace_back([&s] { s.work(); });
        s.acceptor = std::thread([&s] { s.acceptLoop(); });
    } catch (...) {
        s.stop();
        throw;
    }
    return *this;
}
void HttpServer::stop() { impl_->stop(); }
std::uint16_t HttpServer::port() const { return impl_->boundPort; }

} // namespace g1
