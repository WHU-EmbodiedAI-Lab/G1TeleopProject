#include "g1/cameras.hpp"
#include "g1/motion.hpp"
#include "g1/n17.hpp"
#include "g1/runtime.hpp"
#include "g1/http.hpp"
#include <openssl/rand.h>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <thread>
#include <sys/stat.h>
#include <fcntl.h>
#include <arpa/inet.h>
#include <regex>
#include <unistd.h>

namespace {
using namespace g1;
volatile std::sig_atomic_t stopping = 0;
void shutdown_request(int) { stopping = 1; }
std::string line(const std::string &path) {
    std::ifstream file(path);
    std::string text;
    if (!std::getline(file, text))
        throw std::runtime_error("missing settings");
    return text;
}
bool managed() {
    auto id = std::getenv("INVOCATION_ID");
    if (!id || !*id)
        return false;
    FILE *f = popen("/usr/bin/timeout 2 /usr/bin/systemctl show g1-runtime@standby.service "
                    "--property=InvocationID,Restart,MainPID,KillMode",
                    "r");
    if (!f)
        return false;
    char buf[512];
    std::map<std::string, std::string> values;
    while (fgets(buf, sizeof buf, f)) {
        std::string s(buf);
        auto at = s.find('=');
        if (at != std::string::npos)
            values[s.substr(0, at)] = s.substr(at + 1, s.find('\n') - at - 1);
    }
    return pclose(f) == 0 && values["InvocationID"] == id && values["Restart"] == "always" &&
           values["MainPID"] == std::to_string(getpid()) &&
           (values["KillMode"] == "mixed" || values["KillMode"] == "control-group");
}
void initialize(const std::string &path) {
    if (mkdir(path.c_str(), 0700))
        throw std::runtime_error("key directory must be absent and its parent must exist");
    for (auto name : {"mac.token", "api.token"}) {
        unsigned char raw[32];
        if (RAND_bytes(raw, sizeof raw) != 1)
            throw std::runtime_error("randomness unavailable");
        std::string value;
        const char *hex = "0123456789abcdef";
        for (auto b : raw) {
            value += hex[b >> 4];
            value += hex[b & 15];
        }
        value += '\n';
        int fd =
            open((path + "/" + name).c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (fd < 0)
            throw std::runtime_error("key creation failed");
        auto n = write(fd, value.data(), value.size());
        if (close(fd) || n != ssize_t(value.size()))
            throw std::runtime_error("key write failed");
    }
}
Json read_peers(const std::string &path) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0 && errno == ENOENT)
        return Json::object();
    struct stat st{};
    bool ok = fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
              st.st_nlink == 1 && ((st.st_mode & 07777) == 0600 || (st.st_mode & 07777) == 0400) &&
              st.st_size > 0 && st.st_size <= 1024;
    char buf[1025];
    auto n = ok ? read(fd, buf, sizeof buf) : -1;
    if (fd >= 0)
        close(fd);
    if (!ok || n != st.st_size)
        throw std::runtime_error("invalid peers file or permissions");
    auto peers = Json::parse(buf, buf + n);
    if (!peers.is_object())
        throw std::runtime_error("invalid peers");
    return peers;
}
bool peer(const std::string &text) {
    in_addr address{};
    if (inet_pton(AF_INET, text.c_str(), &address) != 1)
        return false;
    auto first = ntohl(address.s_addr) >> 24;
    return first > 0 && first != 127 && first < 224;
}
Json config(const std::string &path) {
    auto c = Json::parse(std::ifstream(path));
    for (auto key : {"keys", "assets", "raw_dir", "dataset_dir", "task", "vuer_cert", "vuer_key", "usb_dir",
                     "bind", "interface"})
        if (!c.at(key).is_string() || c.at(key) == "")
            throw std::runtime_error("missing required setting");
    auto &devices = c.at("devices");
    std::set<std::string> explicit_paths;
    for (const std::string name : {"front", "left", "right"}) {
        // Preserve front-only configurations by resolving missing wrist devices
        // by their calibrated USB ports. Never pick a random /dev/video index.
        if (name != "front" && !devices.contains(name))
            devices[name] = "auto";
        const auto path = devices.at(name).get<std::string>();
        if (path != "auto" && (path.rfind("/dev/", 0) != 0 || path.size() <= 5 ||
                               path.find("..") != std::string::npos || path.find(char(0)) != std::string::npos ||
                               !explicit_paths.insert(path).second))
            throw std::runtime_error("invalid camera setting");
    }
    auto converter = c.value("converter", "");
    if (!converter.empty() && (converter.front() != '/' || converter.find(char(0)) != std::string::npos))
        throw std::runtime_error("converter must be an absolute path");
    if (c.value("n17_targets", false) && !c.value("n17_enabled", false))
        throw std::runtime_error("N1.7 disabled");
    const auto keys = c.at("keys").get<std::string>();
    auto peers = read_peers(keys + "/peers.json");
    if (!std::regex_match(c.at("interface").get<std::string>(), std::regex("[[:alnum:]_.-]{1,15}")))
        throw std::runtime_error("invalid interface");
    for (auto key : {"n17_enabled", "n17_targets", "vision_independent", "mac_stop_only", "ipc"})
        if (c.contains(key) && !c.at(key).is_boolean())
            throw std::runtime_error("invalid service switch");
    if (c.contains("calibrated_hand_ranges")) {
        auto &pairs = c.at("calibrated_hand_ranges");
        if (!pairs.is_array() || pairs.size() != 12)
            throw std::runtime_error("expected 12 hand calibration pairs");
        for (auto &pair : pairs)
            if (!pair.is_array() || pair.size() != 2 || !pair[0].is_number() || !pair[1].is_number() ||
                std::abs(pair[0].get<double>() - pair[1].get<double>()) < .001)
                throw std::runtime_error("invalid calibration");
    }
    for (auto p : {std::pair{"vision_ip", "G1_VISION_IP"}, std::pair{"monitor_ip", "G1_MONITOR_IP"}}) {
        auto env = std::getenv(p.second);
        c[p.first] = env ? std::string(env) : peers.value(p.second, c.value(p.first, ""));
    }
    if (!peer(c.at("vision_ip")) || (c.at("monitor_ip") != "" && !peer(c.at("monitor_ip"))) ||
        c.at("vision_ip") == c.at("monitor_ip"))
        throw std::runtime_error("missing or ambiguous peer settings");
    return c;
}
} // namespace
int main(int argc, char **argv) try {
    using namespace g1;
    if (argc != 3) {
        std::cerr << "g1_server --check CONFIG | --serve CONFIG | --init-keys ABSENT_DIRECTORY\n";
        return 2;
    }
    umask(0077);
    std::string mode = argv[1];
    if (mode == "--init-keys") {
        initialize(argv[2]);
        return 0;
    }
    if (mode != "--check" && mode != "--serve")
        return 2;
    auto cfg = config(argv[2]);
    std::string keys = cfg.at("keys");
    auto auth = load_tokens(keys);
    if (mode == "--check") {
        Network::check(cfg);
        Motion kinematics(cfg.at("assets"));
        if (cfg.value("n17_enabled", false)) {
            N17 profile(cfg.at("n17_stats"));
        }
        std::cout << "Settings, credentials, TLS keys, URDF and enabled N1.7 statistics checked. No DDS, "
                     "cameras or network started.\n";
        return 0;
    }
#ifndef G1_WITH_DDS
    std::cerr << "This build excludes the Unitree DDS backend. No service started.\n";
    return 2;
#else
    std::signal(SIGINT, shutdown_request);
    std::signal(SIGTERM, shutdown_request);
    std::signal(SIGPIPE, SIG_IGN);
    Storage storage(keys, auth.first, line("/proc/sys/kernel/random/boot_id"));
    auto device = dds_device(cfg.at("interface"));
    Cameras cameras(cfg);
    Runtime server(cfg, *device, [&](auto &name) { return cameras.get(name); }, storage, managed());
    HttpServer api(auth.first, auth.second,
                   [&](auto &role, auto &action, auto &body) { return server.api(role, action, body); });
    server.start();
    {
        // Also detach on startup failure, before server is destroyed.
        struct Detach {
            Cameras &source;
            ~Detach() { source.on_image({}); }
        } detach{cameras};
        cameras.on_image([&](const std::string &name, const Image &image) { server.image(name, image); });
        auto routes = server.routes();
        routes.preview = [&](const auto &name, int fps, PreviewQuality quality) {
            return cameras.preview(name, fps, quality);
        };
        Network network(cfg, std::move(routes));
        api.start();
        while (!stopping && !server.restart_requested())
            std::this_thread::sleep_for(std::chrono::milliseconds(25));
        if (server.restart_requested())
            std::this_thread::sleep_for(std::chrono::milliseconds(200));
        api.stop();
    }
    server.stop();
    return 0;
#endif
} catch (const nlohmann::json::exception &) {
    std::cerr << "Invalid JSON configuration, credential metadata or model profile.\n";
    return 1;
} catch (const std::exception &e) {
    std::cerr << "G1 startup failed: " << e.what() << "\n";
    return 1;
}
