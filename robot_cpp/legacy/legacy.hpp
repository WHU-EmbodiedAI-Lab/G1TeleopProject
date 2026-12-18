#pragma once
#include <nlohmann/json.hpp>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace g1::legacy {
namespace fs = std::filesystem;
using std::string;
using Json = nlohmann::json;
using namespace std::chrono_literals;
constexpr size_t maxChunk = 8 * 1024 * 1024, maxJson = 512 * 1024;
using Peer = std::pair<string, unsigned short>;
struct Error : std::runtime_error {
    int status;
    Error(int n, const string &reason) : std::runtime_error(reason), status(n) {}
};
struct Reply {
    int code;
    string body, mime;
    Reply(const Json &j, int status = 200)
        : code(status), body(j.dump()), mime("application/json; charset=utf-8") {}
    Reply(string data, string type) : code(200), body(std::move(data)), mime(std::move(type)) {}
};
struct Request {
    string method, target, data;
    bool has_length;
};
struct Service {
    virtual Reply dispatch(const Request &) = 0;
    virtual void checkpoint() {}
    virtual ~Service() = default;
};
std::int64_t mono();
std::int64_t unixTime();
string readFile(const fs::path &);
string trim(const string &);
string env(const char *name, string fallback);
string run(const std::vector<string> &args, std::chrono::milliseconds timeout);
string sign(const string &key, const string &value);
bool same(const string &a, const string &b);
string sha256(const fs::path &);
std::vector<string> split(const string &, char);
void loopHttp(Service &, const string &key, const string &address, unsigned short port,
              const std::function<bool()> &quitting, bool isPanel);
std::set<Peer> endpoints(const string &lines, const string &interface);
bool invite(const Peer &, const string &, unsigned short panel, unsigned short capture);
void discover(const string &, unsigned short panel, unsigned short capture, const std::function<bool()> &);
std::unique_ptr<Service> panel(const Json &);
std::unique_ptr<Service> capture(const Json &);
using Frame = std::pair<Json, string>;
Frame cameraFrame(const string &name, const string &packet);
struct Sensors {
    virtual Json status() = 0;
    virtual Json stop() = 0;
    virtual ~Sensors() = default;
};
std::unique_ptr<Sensors> sensors(const fs::path &dir, const Json &config);
} // namespace g1::legacy
