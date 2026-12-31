#include "g1/vision.hpp"
#include "tracking_fixture.hpp"
#include <fstream>
#include <iostream>
#include <stdexcept>
using Json = nlohmann::json;
using Bytes = std::vector<std::uint8_t>;
#define CHECK(x)                                                                                             \
    do {                                                                                                     \
        if (!(x))                                                                                            \
            throw std::runtime_error("failed: " #x);                                                         \
    } while (false)
namespace {
void rejected(const Bytes &packet) {
    try {
        g1::parse_vuer(packet);
    } catch (const std::invalid_argument &) {
        return;
    }
    throw std::runtime_error("accepted invalid Vuer frame");
}
void protocol() {
    Json points = std::vector<double>(400, 0.0);
    for (auto i : {0, 5, 10, 15})
        points[i] = 1;
    Json hands = {{"ts", 123},
                  {"etype", "HAND_MOVE"},
                  {"key", "hands"},
                  {"value",
                   {{"left", points},
                    {"right", points},
                    {"leftState", Json::object()},
                    {"rightState", Json::object()}}}};
    CHECK(g1::parse_vuer(Json::to_msgpack(hands)) == hands);
    Json compact = hands, padded = hands;
    for (const auto *key : {"left", "right"}) {
        auto &source = compact["value"][key];
        source = Json::array();
        for (int i = 0; i < 88; ++i) {
            double value = (key[0] == 'l' ? -1. : 1.) * (i + 1) / 128.;
            source.push_back(value);
            int target = i < 16 ? i : 16 * (1 + (i - 16) / 3) + 12 + (i - 16) % 3;
            padded["value"][key][target] = value;
        }
    }
    auto compact_packet = Json::to_msgpack(compact);
    const auto expanded = g1::parse_vuer(compact_packet);
    CHECK(expanded == padded);
    CHECK(expanded.at("value").at("left").at(16).is_number_integer());
    CHECK(g1::parse_vuer(Json::to_msgpack(padded)) == expanded);
    CHECK(compact_packet.size() < Json::to_msgpack(padded).size());
    for (auto *key : {"left", "right"}) {
        auto mixed = compact;
        mixed["value"][key] = points;
        rejected(Json::to_msgpack(mixed));
        auto invalid = compact;
        invalid["value"][key][87] = std::numeric_limits<double>::quiet_NaN();
        rejected(Json::to_msgpack(invalid));
        invalid["value"][key][87] = true;
        rejected(Json::to_msgpack(invalid));
        invalid["value"][key].erase(87);
        rejected(Json::to_msgpack(invalid));
    }
    compact["value"].erase("leftState");
    rejected(Json::to_msgpack(compact));
    auto broken = Json::to_msgpack(hands);
    broken.pop_back();
    rejected(broken);
    rejected(Bytes(8192, 0x91));
    rejected({0x82, 0xa1, 'a', 1, 0xa1, 'a', 2});
    hands["value"]["left"][15] = std::numeric_limits<double>::infinity();
    rejected(Json::to_msgpack(hands));
    hands["value"]["left"][15] = 1;
    hands["value"]["right"].erase(0);
    rejected(Json::to_msgpack(hands));
    Json head = {{"ts", 456},
                 {"etype", "CAMERA_MOVE"},
                 {"key", "defaultCamera"},
                 {"value", {{"camera", {{"matrix", std::vector<double>(16, 0.1)}}}}}};
    CHECK(g1::parse_vuer(Json::to_msgpack(head)) == head);
    auto scoped = head;
    scoped["manual_epoch"] = 42;
    rejected(Json::to_msgpack(scoped));
    scoped["manual_runtime"] = 123456;
    CHECK(g1::parse_vuer(Json::to_msgpack(scoped)) == scoped);
    scoped["return_runtime"] = 123456;
    scoped["return_epoch"] = 42;
    rejected(Json::to_msgpack(scoped));
    auto tagged = head;
    tagged["return_epoch"] = 42;
    rejected(Json::to_msgpack(tagged));
    tagged["return_runtime"] = 123456;
    CHECK(g1::parse_vuer(Json::to_msgpack(tagged)) == tagged);
    for (auto name : {"return_runtime", "return_epoch", "ts"}) {
        for (const auto &invalid : Json::array({-1, 0, 0.5, "1", 9007199254740992ULL})) {
            auto bad = tagged;
            bad[name] = invalid;
            rejected(Json::to_msgpack(bad));
        }
    }
    auto hand = tracking_fixture::hands();
    hand["return_epoch"] = 42;
    hand["return_runtime"] = 123456;
    rejected(Json::to_msgpack(hand));
    // Vuer is tracking-only. JPEGs have no place in either event.
    head["value"]["camera"]["matrix"] = Json::binary({0xff, 0xd8, 0xff, 0xd9});
    rejected(Json::to_msgpack(head));
}

void cameras() {
    const std::string key(64, 'b'), token = "Bearer " + key;
    const std::string camera = "/v1/camera/front";
    for (const std::string query : {"", "?fps=10", "?fps=15"}) {
        const auto request = g1::camera_request(camera + query, token, key);
        CHECK(request.status == 200 && request.fps == 10 && request.name == "front" && !request.local_record);
    }
    for (const std::string name : {"head", "front/", "other", "left_full", "right_full", "full"})
        CHECK(g1::camera_request("/v1/camera/" + name + "?fps=10", token, key).status == 404);
    for (const std::string name : {"left", "right"}) {
        const auto path = "/v1/camera/" + name;
        CHECK(g1::camera_request(path, "", key).status == 401);
        CHECK(g1::camera_request(path + "?fps=10&local_record=1", token, key, true).status == 403);
        const auto request = g1::camera_request(path, token, key);
        CHECK(request.status == 200 && request.name == name && request.fps == 10);
        for (int rate : {10, 30, 60})
            for (const std::string quality : {"auto", "smooth", "balanced", "detail"}) {
                const auto url = path + "?fps=" + std::to_string(rate) + "&quality=" + quality;
                const auto req = g1::camera_request(url, token, key);
                CHECK(req.status == 200 && req.name == name && req.fps == rate);
                CHECK(req.automatic == (quality == "auto"));
            }
    }
    using Q = g1::PreviewQuality;
    for (const int rate : {10, 30, 60}) {
        const auto prefix = camera + "?fps=" + std::to_string(rate);
        for (const std::string option : {"auto", "smooth", "balanced", "detail"}) {
            const auto parsed = g1::camera_request(prefix + "&quality=" + option, token, key);
            CHECK(parsed.status == 200 && parsed.fps == rate && !parsed.local_record);
            CHECK(parsed.automatic == (option == "auto"));
            CHECK(parsed.quality == (option == "detail" ? Q::detail :
                                    option == "balanced" ? Q::balanced : Q::smooth));
        }
        auto request = g1::camera_request(prefix, token, key);
        CHECK(request.automatic == (rate != 10));
        CHECK(request.quality == (rate == 10 ? Q::legacy : Q::smooth));
        g1::AdaptivePreview adaptive;
        for (int i = 0; i < 3 * rate - 1; ++i)
            adaptive.sample(rate, .4 / rate);
        CHECK(adaptive.quality() == Q::smooth);
        adaptive.sample(rate, .4 / rate);
        CHECK(adaptive.quality() == Q::balanced);
        for (int i = 0; i < 3; ++i)
            adaptive.sample(rate, 1.3 / rate);
        CHECK(adaptive.quality() == Q::smooth);
    }
    const auto local = camera + "?fps=10&local_record=1";
    CHECK(g1::camera_request(local, "", key, true).status == 401);
    CHECK(g1::camera_request(local, token, key).status == 403);
    auto recorder = g1::camera_request(local, token, key, true);
    CHECK(recorder.status == 200 && recorder.local_record && recorder.name == "front" && recorder.fps == 10);
    CHECK(g1::camera_request("/health", token, key).status == 200);
    CHECK(g1::camera_request("/health", token + "x", key).status == 401);
    CHECK(g1::camera_request("/health", token, std::string(64, 'c')).status == 401);
    CHECK(g1::camera_request("/health", "Bearer " + std::string(64, 'z'), std::string(64, 'z')).status ==
          401);
    for (const std::string query : {"?fps=99", "?fps=10&fps=15", "?fps=10&local_record=1&local_record=1",
                                    "?fps=10&local_record=0", "?fps=10&left=1", "?fps=60&local_record=1",
                                    "?fps=30&quality=bad", "?fps=30&quality=auto&quality=auto",
                                    "?fps=30&quality=smooth&local_record=1", "?fps=59&quality=auto"})
        CHECK(g1::camera_request(camera + query, token, key, true).status == 400);
    g1::CameraAck viewer, other;
    CHECK(!viewer.receive("ack"));
    CHECK(viewer.take() && !viewer.take());
    CHECK(other.take() && other.receive("ack"));
    CHECK(!viewer.receive("ACK") && viewer.in_flight() == 1);
    CHECK(viewer.receive("ack") && viewer.take() && viewer.receive("ack"));
    CHECK(!viewer.receive("ack") && viewer.in_flight() == 0);
    CHECK(!viewer.take(3) && viewer.take(2) && viewer.take(2) && !viewer.take(2));
    CHECK(viewer.receive("ack") && viewer.in_flight() == 1 && viewer.take(2));
    CHECK(viewer.receive("ack") && viewer.receive("ack") && viewer.in_flight() == 0);
}
Json controls(const std::string &dir) {
    const std::string peer = "192.0.2.100", monitor = "192.0.2.101";
    Json s = {{"mode", "vision"},
              {"reason", "vision_selected"},
              {"mac_online", true},
              {"epoch", 25},
              {"sample", 44},
              {"runtime_id", 75},
              {"battery", 52},
              {"locked", false},
              {"ready", true},
              {"vision_following", false},
              {"vision_online", false},
              {"restart_pending", false},
              {"returning", false},
              {"can_restart", true},
              {"supervision_required", true},
              {"hold_confirmed", false},
              {"runtime_ready", false}};
    Json c = {{"vision_ip", peer}, {"monitor_ip", monitor}, {"teleop_port", true}, {"hb_age", 0.1}};
    std::vector<std::string> commands;
    g1::VisionPower battery;
    auto now = g1::VisionPower::Clock::now();
    auto req = [&](std::string method, std::string path, std::string address, Json headers = Json::object()) {
        return g1::vision_route(
            method, path, address, headers, s, c,
            [&](const std::string &cmd) {
                commands.push_back(cmd);
                Json response{{"ok", true}, {"msg", "ok"}};
                if (cmd.rfind("CMD_SET_HOME.", 0) == 0)
                    response["home_revision"] = 4;
                return response;
            },
            [&](const Json &power) { battery.record(power, now); });
    };
    CHECK(req("GET", "/health", "0.0.0.0").second.at("ok") == true);
    const auto status = req("GET", "/state", peer, {{"X-G1-Vision-Power", "0,charging"}}).second;
    CHECK(status.at("proc") == "running" && status.at("hb").at("G1_BATTERY") == 52);
    CHECK(status.at("ready") == true && !status.contains("vision_ip"));
    CHECK(status.at("hb").at("CONTROL_EPOCH") == 25 && status.at("hb").at("CONTROL_SAMPLE") == 44);
    CHECK(status.at("hb").at("CAN_RESTART") == true);
    CHECK(status.at("hb").at("VISION_INDEPENDENT") == false);
    Json independent = s;
    independent["vision_independent"] = true;
    independent["mac_online"] = false;
    CHECK(g1::vision_state(independent, c).at("hb").at("VISION_INDEPENDENT") == true);
    independent["mac_stop_only"] = true;
    independent["supervision_required"] = false;
    auto standalone = g1::vision_state(independent, c).at("hb");
    CHECK(standalone.at("G1_SUPERVISED") && standalone.at("MAC_STOP_ONLY") &&
          !standalone.at("MAC_ONLINE") && !standalone.at("MAC_ESTOP") && standalone.at("AUTO_API"));
    CHECK(standalone.at("CAN_ESTOP") == true && standalone.at("ESTOP_SOURCE").is_null());
    CHECK(standalone.at("CAN_SET_HOME") == false && standalone.at("HOME_CUSTOM") == false);
    CHECK(standalone.at("HOME_SAVING") == false && standalone.at("HOME_SAVE_ERROR") == false &&
          standalone.at("HOME_REVISION") == 0);
    independent["reason"] = "mac_stop";
    CHECK(g1::vision_state(independent, c).at("hb").at("MAC_ESTOP") == true);
    CHECK(g1::vision_state(independent, c).at("hb").at("ESTOP_SOURCE") == "mac");
    independent["reason"] = "maintenance_lock";
    CHECK(g1::vision_state(independent, c).at("hb").at("MAC_ESTOP") == false);
    CHECK(g1::vision_state(independent, c).at("hb").at("ESTOP_SOURCE").is_null());
    CHECK(battery.snapshot(now).at("vision_battery") == 0);
    CHECK(battery.snapshot(now + std::chrono::milliseconds(3000)).at("vision_battery").is_null());
    auto limited = req("GET", "/state", monitor, {{"X-G1-Vision-Power", "53,charging"}}).second;
    CHECK(limited.at("hb").size() == 2 && !limited.contains("raw_dir"));
    CHECK(battery.snapshot(now).at("vision_battery") == 0);
    req("GET", "/state", peer, {{"x-g1-vision-power", "65,unplugged"}});
    CHECK(battery.snapshot(now).at("vision_battery") == 65);
    req("GET", "/state", peer, {{"X-G1-Vision-Power", "065,unplugged"}});
    CHECK(battery.snapshot(now).at("vision_battery").is_null());
    CHECK(req("GET", "/state", "192.0.2.102").first == 403);
    CHECK(req("GET", "/state", "127.0.0.1").first == 200);
    const std::string start = "/cmd?c=CMD_START.25.43", home = "/cmd?c=CMD_PAUSE_HOME.25.43";
    const std::string restart = "/cmd?c=CMD_RESTART.25.43";
    const std::string service = "/cmd?c=CMD_SERVICE_RESTART.75.25.12345";
    CHECK(req("POST", service, peer).second.at("ok") == false);
    c["service_restart_ms"] = 12346;
    CHECK(req("GET", service, peer).first == 403);
    CHECK(req("POST", service, peer, {{"Origin", "null"}}).first == 403);
    CHECK(req("POST", service, peer, {{"Content-Length", "1"}}).first == 400);
    for (const auto &suffix : {"", "0.25.12345", "075.25.12345", "75.025.12345", "75.25.12345.1",
                               "75.25.012345", "75.25.9007199254740992", "75.25.12345&x=y"})
        CHECK(req("POST", std::string("/cmd?c=CMD_SERVICE_RESTART.") + suffix, peer).first == 403);
    CHECK(g1::service_restart_fields("CMD_SERVICE_RESTART.9007199254740991.9007199254740991.12345")
              .at("epoch") == 9007199254740991ULL);
    CHECK(req("POST", service, peer).second.at("ok") == true);
    CHECK(commands.back() == service.substr(7));
    commands.pop_back();
    c.erase("service_restart_ms");
    auto outcome = s;
    outcome["reason"] = "transition_lease_lost";
    outcome["gait_reason"] = "transition_cancelled";
    const auto failed = g1::vision_state(outcome, c).at("hb");
    CHECK(failed.at("CONTROL_REASON") == "transition_lease_lost" && failed.at("MODE_ISSUE").is_string() &&
          failed.at("GAIT_REASON") == "transition_cancelled");
    CHECK(status.at("hb").at("MODE_ISSUE").is_null());
    const std::string resume = "/cmd?c=CMD_RESUME.25.43";
    const std::string stop = "/cmd?c=CMD_ESTOP", set_home = "/cmd?c=CMD_SET_HOME.25.43";
    for (const auto &address : {monitor, std::string("127.0.0.1"), std::string("192.0.2.102")}) {
        CHECK(req("GET", start, address).first == 403);
        CHECK(req("POST", restart, address).first == 403);
        CHECK(req("POST", service, address).first == 403);
        CHECK(req("POST", resume, address).first == 403);
        CHECK(req("POST", stop, address).first == 403);
        CHECK(req("POST", set_home, address).first == 403);
        CHECK(req("POST", home, address).first == 403);
    }
    CHECK(req("GET", stop, peer).first == 403);
    CHECK(req("POST", stop + ".25.43", peer).first == 403);
    CHECK(req("POST", stop, peer, {{"Origin", "null"}}).first == 403);
    CHECK(req("POST", stop, peer, {{"Content-Length", "1"}}).first == 400);
    CHECK(req("GET", set_home, peer).first == 403);
    CHECK(req("GET", resume, peer).first == 403);
    CHECK(req("POST", resume, peer).second.at("ok") == false);
    CHECK(req("GET", start, peer, {{"Origin", "null"}}).first == 403);
    CHECK(req("POST", home, peer, {{"Content-Length", "1"}}).first == 400);
    CHECK(req("POST", home, peer, {{"Content-Length", "0"}, {"content-length", "0"}}).first == 400);
    CHECK(req("POST", start, peer).first == 403);
    CHECK(req("GET", home, peer).first == 403);
    CHECK(req("GET", restart, peer).first == 403);
    for (const auto &suffix : {"", ".25.43.1", ".25.043", ".25.0", ".25.9007199254740992",
                               ".25.43&c=CMD_PAUSE", ".25.+43", ".25.43\n", ".25.%34%33"}) {
        CHECK(req("POST", std::string("/cmd?c=CMD_RESTART") + suffix, peer).first == 403);
        CHECK(req("POST", std::string("/cmd?c=CMD_SET_HOME") + suffix, peer).first == 403);
    }
    CHECK(req("POST", "/record/start", peer).second.at("ok") == false);
    CHECK(req("POST", "/record/stop", peer).second.at("ok") == true);
    CHECK(req("POST", "/cmd?c=CMD_RESTART.25.45", peer).second.at("ok") == false);
    c["hb_age"] = 0.7;
    CHECK(req("POST", restart, peer).second.at("ok") == false);
    c["hb_age"] = 0.01;
    c["record_pending"] = true;
    CHECK(req("POST", restart, peer).second.at("ok") == false);
    c["record_pending"] = false;
    CHECK(commands.empty());
    // A stale heartbeat or a busy controller must never prevent the paired headset from stopping.
    {
        const auto saved = s;
        s["mode"] = "api";
        s["ready"] = false;
        s["epoch"] = s["sample"] = nullptr;
        c["hb_age"] = 4.;
        c["recording"] = true;
        CHECK(req("GET", "/state", peer).second.at("hb").at("CAN_ESTOP") == true);
        CHECK(req("POST", stop, peer).second.at("ok") == true);
        s["mode"] = "vision";
        s["returning"] = true;
        CHECK(req("POST", stop, peer, {{"Content-Length", "0"}}).second.at("ok") == true);
        CHECK(commands == std::vector<std::string>({"CMD_ESTOP", "CMD_ESTOP"}));
        commands.clear();
        s = saved;
        c["hb_age"] = .01;
        c["recording"] = false;
    }
    CHECK(req("POST", restart, peer, {{"Content-Length", "0"}}).second.at("ok") == true);
    CHECK(req("GET", start, peer).second.at("ok") == true);
    s["vision_online"] = true;
    s["vision_following"] = true;
    s["epoch"] = 26;
    s["runtime_ready"] = true;
    s["home_available"] = true;
    s["can_pause_home"] = true;
    s["can_pause_model"] = s["can_pause_sides"] = true;
    auto active = g1::vision_state(s, c);
    CHECK(active.at("following") == true && active.at("hb").at("CAN_PAUSE_HOME") == true);
    CHECK(active.at("hb").at("HOME_AVAILABLE") == true && active.at("hb").at("RETURN_STATE") == "idle");
    {
        const auto saved = s;
        s["can_set_home"] = true;
        auto heartbeat = [&] { return req("GET", "/state", peer).second.at("hb"); };
        CHECK(heartbeat().at("CAN_SET_HOME") == true);
        CHECK(heartbeat().at("CAN_PAUSE_MODEL") && heartbeat().at("CAN_PAUSE_SIDES"));
        auto result = req("POST", "/cmd?c=CMD_SET_HOME.26.44", peer).second;
        CHECK(result.at("ok") == true && result.at("home_revision") == 4);
        CHECK(commands.back() == "CMD_SET_HOME.26.44");
        s["vision_following"] = false;
        s["hold_confirmed"] = s["home_custom"] = true;
        c["home_revision"] = 4;
        auto held = heartbeat();
        CHECK(held.at("CAN_PAUSE_HOME") == true && held.at("CAN_SET_HOME") == true);
        CHECK(held.at("HOME_CUSTOM") == true && held.at("HOME_REVISION") == 4);
        for (auto key : {"returning", "locked"}) {
            s[key] = true;
            auto unavailable = heartbeat();
            CHECK(!unavailable.at("CAN_PAUSE_HOME") && !unavailable.at("CAN_SET_HOME"));
            CHECK(!unavailable.at("CAN_PAUSE_MODEL") && !unavailable.at("CAN_PAUSE_SIDES"));
            s[key] = false;
        }
        for (auto key : {"recording", "record_pending", "home_saving"}) {
            c[key] = true;
            auto unavailable = heartbeat();
            CHECK(!unavailable.at("CAN_PAUSE_HOME") && !unavailable.at("CAN_SET_HOME"));
            CHECK(!unavailable.at("CAN_PAUSE_MODEL") && !unavailable.at("CAN_PAUSE_SIDES"));
            CHECK(unavailable.at("HOME_SAVING") == (std::string(key) == "home_saving"));
            c[key] = false;
        }
        c["home_save_error"] = true;
        CHECK(heartbeat().at("HOME_SAVE_ERROR") == true && heartbeat().at("HOME_REVISION") == 4);
        c["home_save_error"] = false;
        c["home_revision"] = 5;
        CHECK(heartbeat().at("HOME_SAVE_ERROR") == false && heartbeat().at("HOME_REVISION") == 5);
        s = saved;
    }
    for (const auto *state : {"moving", "settling", "completed", "unsettled", "rejected", "cancelled",
                              "interrupted"}) {
        Json progress = s;
        progress["return_state"] = state;
        CHECK(g1::vision_state(progress, c).at("hb").at("RETURN_STATE") == state);
    }
    CHECK(req("POST", "/record/start", peer).second.at("ok") == true);
    c["recording"] = true;
    CHECK(req("POST", "/record/start", peer).second.at("ok") == true);
    CHECK(!g1::vision_state(s, c).at("hb").at("CAN_PAUSE_HOME").get<bool>());
    CHECK(req("POST", "/record/stop", peer).second.at("ok") == true);
    c["recording"] = false;
    CHECK(req("POST", "/cmd?c=CMD_PAUSE_HOME.26.44", peer).second.at("ok") == true);
    CHECK(req("GET", "/cmd?c=CMD_PAUSE", peer).second.at("ok") == true);
    CHECK(commands == std::vector<std::string>({"CMD_RESTART.25.43", "CMD_START.25.43", "CMD_SET_HOME.26.44",
                                                "CMD_RECORD_TOGGLE", "CMD_RECORD_TOGGLE",
                                                "CMD_PAUSE_HOME.26.44", "CMD_PAUSE"}));
    for (std::string verb : {"CMD_PAUSE_MODEL", "CMD_PAUSE_SIDES"}) {
        const auto path = "/cmd?c=" + verb + ".26.44";
        CHECK(req("GET", path, peer).first == 403);
        CHECK(req("POST", path, monitor).first == 403);
        CHECK(req("POST", path + ".1", peer).first == 403);
        CHECK(req("POST", path, peer).second.at("ok") == true);
        CHECK(commands.back() == verb + ".26.44");
        commands.pop_back();
    }
    s = independent;
    s["mode"] = "stopped";
    s["locked"] = s["can_resume"] = true;
    CHECK(req("POST", resume, peer).second.at("ok") == false); // Maintenance lock.
    s["reason"] = "mac_stop";
    CHECK(req("POST", "/cmd?c=CMD_RESUME.24.43", peer).second.at("ok") == false);
    CHECK(req("POST", "/cmd?c=CMD_RESUME.25.45", peer).second.at("ok") == false);
    for (auto key : {"initializing", "recording", "record_pending", "stopping"}) {
        c[key] = true;
        CHECK(req("POST", resume, peer).second.at("ok") == false);
        c[key] = false;
    }
    CHECK(commands.back() == "CMD_PAUSE");
    CHECK(req("POST", resume, peer).second.at("ok") == true);
    CHECK(commands.back() == "CMD_RESUME.25.43");
    s["reason"] = "vision_stop_emergency";
    auto stopped = req("GET", "/state", peer).second.at("hb");
    CHECK(stopped.at("MAC_ESTOP") && stopped.at("ESTOP_SOURCE") == "vision" && stopped.at("CAN_RESUME"));
    CHECK(req("POST", "/cmd?c=CMD_RESUME.24.43", peer).second.at("ok") == false);
    c["recording"] = true;
    CHECK(req("POST", resume, peer).second.at("ok") == false);
    c["recording"] = false;
    CHECK(req("POST", resume, peer).second.at("ok") == true);
    CHECK(commands.back() == "CMD_RESUME.25.43");
    s["reason"] = "writer_failed";
    CHECK(req("POST", resume, peer).second.at("ok") == false);
    for (const std::string action : {"CMD_UPPER", "CMD_MOBILE", "CMD_FULL", "CMD_SPORT", "CMD_OFF", "CMD_CANCEL_MODE",
                                     "CMD_HEAD_ON", "CMD_HEAD_OFF"}) {
        const auto path = "/cmd?c=" + action + ".25.43";
        CHECK(req("GET", path, peer).first == 403);
        CHECK(req("POST", path, monitor).first == 403);
        CHECK(req("POST", path + ".5", peer).first == 403);
        CHECK(req("POST", "/cmd?c=" + action + ".0.43", peer).first == 403);
        CHECK(req("POST", path, peer).second.at("ok") == true);
        CHECK(commands.back() == action + ".25.43");
    }
    const std::string arms = "/cmd?c=CMD_START_ARMS.25.43";
    CHECK(req("POST", arms, peer).first == 403);
    CHECK(req("GET", arms, monitor).first == 403);
    CHECK(req("GET", arms + ".1", peer).first == 403);
    CHECK(req("GET", arms, peer).second.at("ok") == true);
    CHECK(commands.back() == "CMD_START_ARMS.25.43");
    for (const std::string action : {"CMD_TAKEOVER", "CMD_STOP", "CMD_FULL_AUTO"})
        CHECK(req("POST", "/cmd?c=" + action + ".25.43", peer).first == 403);
    CHECK(req("POST", "/cmd?c=CMD_HEAD_OFF", peer).second.at("ok") == true);
    if (!dir.empty())
        std::ofstream(dir + "/active.json") << active;
    return status;
}

void swift_wire(const std::string &dir, const Json &state) {
    auto read = [&](const char *file) {
        std::ifstream in(dir + "/" + file, std::ios::binary);
        CHECK(in.good());
        return Bytes(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
    };
    auto hands = g1::parse_vuer(read("hands.msgpack"));
    auto head = g1::parse_vuer(read("head.msgpack"));
    CHECK(hands.at("value").at("left").at(12) == -0.125);
    CHECK(hands.at("value").at("right").at(12) == 0.125);
    CHECK(hands.at("value").at("right").at(16).is_number_integer());
    CHECK(head.at("value").at("camera").at("matrix").at(13) == 1.5);
    std::ofstream(dir + "/state.json") << state;
}
} // namespace

int main(int argc, char **argv) {
    protocol();
    cameras();
    const std::string dir = argc == 2 ? argv[1] : "";
    const auto state = controls(dir);
    if (!dir.empty())
        swift_wire(dir, state);
    std::cout << "Vision protocol checks passed\n";
}
