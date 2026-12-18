#include "legacy.hpp"
#include "zsocket.hpp"
#include <algorithm>
#include <map>
#include <mutex>
#include <thread>

namespace g1::legacy {
namespace {
constexpr const char *page =
#include "panel_html.inc"
    ;

Json systemSnapshot() {
    const std::pair<string, string> units[] = {{"standby", "g1-runtime@standby.service"},
                                               {"panel", "g1-runtime@panel.service"},
                                               {"discovery", "g1-runtime@discovery.service"},
                                               {"capture", "g1-runtime@capture.service"},
                                               {"camera", "teleimager.service"},
                                               {"hand", "g1-brainco-visualizer.service"},
                                               {"mdns", "avahi-daemon.service"}};
    std::vector<string> args{"systemctl", "show", "--no-pager",
                             "--property=Id,LoadState,ActiveState,SubState"};
    for (auto &unit : units)
        args.push_back(unit.second);
    auto text = run(args, 1500ms);
    std::map<string, Json> status;
    Json fields = Json::object();
    for (const auto &line : split(text + "\n\n", '\n')) {
        if (line.empty()) {
            if (fields.contains("Id"))
                status[fields["Id"].get<string>()] = fields;
            fields = Json::object();
        } else {
            auto pos = line.find('=');
            if (pos != string::npos)
                fields[line.substr(0, pos)] = line.substr(pos + 1);
        }
    }
    Json out = {{"unix_ns", unixTime()}, {"services", Json::array()}};
    for (auto &[name, unit] : units) {
        auto data = status.count(unit) ? status.at(unit) : Json::object();
        out["services"].push_back({{"id", name},
                                   {"unit", unit},
                                   {"load_state", data.value("LoadState", "unknown")},
                                   {"active_state", data.value("ActiveState", "unknown")},
                                   {"sub_state", data.value("SubState", "unknown")}});
    }
    if (status.size() != std::size(units))
        out["services_error"] = "部分服务状态无法读取，请检查 PC2 的 systemd。";
    return out;
}

class Panel final : public Service {
    Json state = {
        {"START", false}, {"STOP", false}, {"READY", false}, {"RECORD_RUNNING", false}, {"PAUSED", false}};
    Json snapshot;
    std::int64_t last = 0, next = 0;
    string command = "none", hb, ipc;
    fs::path root;
    std::mutex guard, serviceLock;
    std::atomic<bool> done{false};
    std::thread worker;

    void receive() {
        while (!done)
            try {
                ZSocket socket(ZMQ_SUB, hb, true);
                while (!done) {
                    auto data = socket.receive();
                    if (!data)
                        continue;
                    auto message = Json::parse(*data, nullptr, false);
                    if (!message.is_object())
                        continue;
                    auto flags = Json::object();
                    for (auto &[key, v] : message.items())
                        if (v.is_boolean() || (key == "CONTROL_PHASE" && v.is_string()))
                            flags[key] = v;
                    std::lock_guard lock(guard);
                    state = std::move(flags);
                    last = unixTime();
                }
            } catch (...) {
                std::this_thread::sleep_for(200ms);
            }
    }
    Json send(const string &cmd) {
        Json reply;
        try {
            ZSocket sock(ZMQ_REQ, ipc, false, 2000);
            sock.send(Json{{"reqid", std::to_string(unixTime() / 1e9)}, {"cmd", cmd}}.dump());
            auto response = sock.receive();
            if (!response)
                throw Error(503, "IPC timeout");
            reply = Json::parse(*response);
            if (!reply.is_object())
                throw Error(503, "invalid IPC response");
        } catch (...) {
            reply = {{"status", "error"}, {"msg", "command unavailable"}};
        }
        std::lock_guard lock(guard);
        command = cmd + " -> " + reply.value("status", "?");
        return reply;
    }
    std::vector<string> episodes() const {
        std::vector<string> names;
        std::error_code ec;
        for (auto &entry : fs::directory_iterator(root, ec)) {
            auto name = entry.path().filename().string();
            if (name.find("episode_") == 0)
                names.push_back(name);
        }
        std::sort(names.begin(), names.end());
        return names;
    }

  public:
    explicit Panel(const Json &cfg)
        : hb(cfg.value("ipc_hb", "ipc://@xr_teleoperate_hb.ipc")),
          ipc(cfg.value("ipc_data", "ipc://@xr_teleoperate_data.ipc")),
          root(cfg.value("episode_dir", "/home/unitree/datasets/pick_toothpaste/P1/pick_toothpaste")),
          worker([this] { receive(); }) {}
    ~Panel() override {
        done = true;
        worker.join();
    }
    Reply dispatch(const Request &q) override {
        auto path = q.target.substr(0, q.target.find('?'));
        if (q.method != "GET")
            throw Error(405, "method not allowed");
        if (path == "/")
            return Reply(page, "text/html; charset=utf-8");
        if (path == "/services") {
            std::lock_guard lock(serviceLock);
            if (mono() >= next) {
                snapshot = systemSnapshot();
                next = mono() + 2000000000;
            }
            return snapshot;
        }
        if (path == "/episodes")
            return Json(episodes());
        if (path == "/state") {
            auto names = episodes();
            std::lock_guard lock(guard);
            auto s = state;
            s["hb_age"] = std::nearbyint((unixTime() - last) / 1e7) / 100;
            s["episodes"] = names.size();
            s["latest"] = names.empty() ? "" : names.back();
            s["last_cmd"] = command;
            return s;
        }
        if (path == "/cmd") {
            for (const string cmd : {"CMD_START", "CMD_PAUSE", "CMD_RECORD_TOGGLE", "CMD_STOP"})
                if (q.target == "/cmd?c=" + cmd)
                    return send(cmd);
            return Reply(Json{{"status", "bad cmd"}}, 400);
        }
        return Reply(Json{{"status", "not found"}}, 404);
    }
};
} // namespace
std::unique_ptr<Service> panel(const Json &cfg) { return std::make_unique<Panel>(cfg); }
} // namespace g1::legacy
