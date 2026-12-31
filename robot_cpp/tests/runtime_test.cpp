// End-to-end N1.7 contract test. Only an in-memory drive and SOF marker are used.
#include "g1/runtime.hpp"
#include "g1/motion.hpp"
#include "g1/vision.hpp"
#include "tracking_fixture.hpp"
#include "manual_fixture.hpp"
#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <iostream>
#include <limits>
#include <thread>
#include <unistd.h>
namespace {
using namespace g1;
using namespace std::chrono_literals;
void hand_feedback_window() {
    for (size_t stale : {0u, 1u}) {
        Reading sample;
        sample.hand_stamp.fill(.1);
        sample.hand_stamp[stale] = 0.;
        Output vision;
        vision.source = "vision";
        vision.q[0] = .25;
        vision.hands.emplace();
        vision.hands->at(stale)[0] = .5;
        Output api = vision;
        api.source = "api";
        // The same sample can expire between preflight and the hand dispatch after the arm write.
        assert(sample.filter_hands(vision, .1499) && vision.hands);
        assert(sample.filter_hands(api, .1499) && api.hands);
        assert(sample.filter_hands(vision, .1501) && !vision.hands && vision.q == api.q);
        assert(!sample.filter_hands(api, .1501));
        sample.hand_stamp.fill(.16);
        assert(sample.filter_hands(vision, .17) && !vision.hands);
        vision.hands.emplace();
        assert(sample.filter_hands(vision, .17) && vision.hands);
    }
    Reading missing;
    Output vision;
    vision.source = "vision";
    vision.hands.emplace();
    assert(missing.filter_hands(vision, 1.) && !vision.hands);
    Output api;
    api.source = "api";
    assert(missing.filter_hands(api, 1.)); // An arm-only API command needs no hand sample.
    api.hands.emplace();
    assert(!missing.filter_hands(api, 1.));
}
struct MemoryDrive final : Device {
    std::atomic<unsigned> writes{0}, commands{0};
    std::atomic<bool> switching{false}, go{true};
    bool fail_first_write = false;
    std::function<void(Reading &)> feedback;
    std::function<bool(Output &, WriteTrace &)> inject;
    bool simulation() const override { return true; }
    std::optional<Reading> poll() override {
        Reading r;
        r.body.stamp = monotonic();
        r.hand_stamp.fill(r.body.stamp);
        if (feedback)
            feedback(r);
        return r;
    }
    bool prepare(const std::function<bool()> &allowed) override {
        switching = true;
        while (!go && allowed())
            std::this_thread::sleep_for(1ms);
        return allowed();
    }
    bool activate() override { return true; }
    bool write(Output &out, WriteTrace &trace) override {
        if (++writes == 1 && fail_first_write) {
            trace.stage = "arm_dds";
            return false;
        }
        if (inject)
            return inject(out, trace);
        if (out.source == "api") {
            assert(out.q[0] >= 0 && out.q[0] <= .02);
            assert(out.q[7] == 0);
            if (!out.hands) {
                assert(commands > 0); // The exhausted plan freezes the arms, not the fingers.
                return true;
            }
            assert(out.hands->at(0)[0] >= 0 && out.hands->at(0)[0] <= .02);
            if (out.q[0] > 0 && out.hands->at(0)[0] > .01)
                ++commands;
        }
        return true;
    }
};
struct Temp {
    char path[64] = "/tmp/g1-api-runtime-XXXXXX";
    Temp() { assert(mkdtemp(path)); }
    ~Temp() { std::filesystem::remove_all(path); }
};
template <class Condition> void until(Condition fn) {
    // The relaxed N1.7 target TTL reaches two seconds, above the old budget.
    auto end = monotonic() + 3.0;
    while (!fn()) {
        assert(monotonic() < end);
        std::this_thread::sleep_for(2ms);
    }
}
#ifndef G1_WITH_DDS
// A managed service may have no motor samples at all. A restart must still
// revoke control and persist the correct latch before the process can exit.
void service_restart(const std::string &assets) {
    const std::string peer = "192.0.2.100";
    const auto empty = [](const auto &) { return Image{}; };
    auto request = [](const Json &s, Id stamp) {
        return Json{{"runtime_id", s.at("runtime_id")}, {"epoch", s.at("epoch")},
                    {"service_restart_ms", stamp}, {"confirmed", true}};
    };
    auto path = [](const Json &b) {
        return "/cmd?c=CMD_SERVICE_RESTART." + b.at("runtime_id").dump() + "." +
               b.at("epoch").dump() + "." + b.at("service_restart_ms").dump();
    };
    auto run = [&](bool headset, bool estop, bool maintenance, bool late_fault = false) {
        Temp temp;
        ManualRig::TestGait gait;
        ManualRig::TestDevice drive(gait);
        Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
        const Json cfg{{"assets", assets}, {"raw_dir", temp.path}, {"vision_ip", peer}};
        if (maintenance)
            storage.persist_lock();
        Json ticket;
        {
            Runtime runtime(cfg, drive, empty, storage, true);
            runtime.start();
            const auto routes = runtime.routes();
            const auto post = [&](const Json &b) { return runtime.api("mac", "service_restart", b); };
            const auto vision = [&](const Json &b) {
                return routes.launcher("POST", path(b), peer, {}).second.at("ok").get<bool>();
            };
            if (estop)
                assert(routes.launcher("POST", "/cmd?c=CMD_ESTOP", peer, {}).second.at("ok"));
            const auto status = runtime.api("mac", "status", Json::object()).second;
            const auto hb = routes.launcher("GET", "/state", peer, {}).second.at("hb");
            assert(status.at("sample") == 0 && hb.at("CONTROL_SAMPLE").is_null());
            assert(status.at("service_restart_ms") > 0 && hb.at("SERVICE_RESTART_MS") > 0);
            assert(status.at("runtime_id") == hb.at("RUNTIME_ID") && status.at("epoch") == hb.at("CONTROL_EPOCH"));
            const Id stamp = (headset ? hb.at("SERVICE_RESTART_MS") : status.at("service_restart_ms")).get<Id>();
            ticket = request(status, stamp);
            assert(runtime.api("api", "service_restart", ticket).first == 403);
            auto bad = ticket;
            bad["confirmed"] = false;
            assert(post(bad).first == 400);
            bad = ticket;
            bad["sample"] = 1;
            assert(post(bad).first == 400);
            for (const auto *key : {"runtime_id", "epoch"}) {
                bad = ticket;
                bad[key] = ticket.at(key) == 1 ? 2 : 1;
                assert(post(bad).first == 409 && !vision(bad));
            }
            bad = request(status, stamp + 10000);
            assert(post(bad).first == 409 && !vision(bad));
            if (stamp > 2001) {
                bad = request(status, stamp - 2001);
                assert(post(bad).first == 409 && !vision(bad));
            }
            assert(!routes.command(path(ticket).substr(7)).at("ok").get<bool>());
            assert(routes.launcher("POST", path(ticket), "127.0.0.1", {}).first == 403);
            assert(!runtime.restart_requested() && !routes.heartbeat().at("RESTART_PENDING").get<bool>());
            const Json record{{"runtime_id", ticket.at("runtime_id")}};
            if (!maintenance) {
                assert(runtime.api("mac", "record_start", record).first == 200);
                assert(routes.heartbeat().at("RECORD_RUNNING"));
            }
            if (headset)
                assert(vision(ticket));
            else {
                const auto accepted = post(ticket);
                assert(accepted.first == 200 && accepted.second.at("restart_pending") &&
                       accepted.second.at("locked"));
            }
            const auto pending = routes.heartbeat();
            assert(pending.at("RESTART_PENDING") && pending.at("LOCKED") && !pending.at("CAN_RESUME"));
            assert(!pending.at("RECORD_RUNNING") && runtime.api("mac", "record_start", record).first == 409);
            assert(post(ticket).first == 409 && !vision(ticket));
            const auto duplicate =
                request(runtime.api("mac", "status", Json::object()).second, Id(monotonic() * 1000));
            assert(post(duplicate).first == 409 && !vision(duplicate));
            until([&] { return runtime.restart_requested(); });
            assert(storage.locked() == maintenance);
            if (!maintenance)
                assert(storage.saved_emergency() == (headset || estop ? "vision_stop_emergency" : "mac_stop"));
            if (late_fault)
                assert(routes.command("CMD_STOP").at("ok"));
            runtime.stop();
            assert(storage.locked() == (maintenance || late_fault));
        }
        Runtime next(cfg, drive, empty, storage, true);
        next.start();
        const auto hb = next.routes().heartbeat();
        assert(hb.at("RUNTIME_ID") != ticket.at("runtime_id") && hb.at("LOCKED") &&
               !hb.at("RESTART_PENDING") && !hb.at("START") && !hb.at("MOVING"));
        assert(hb.at("MAINTENANCE_LOCK") == (maintenance || late_fault));
        if (!maintenance && !late_fault)
            assert(hb.at("MAC_ESTOP") && hb.at("ESTOP_SOURCE") == (headset || estop ? "vision" : "mac"));
        assert(next.api("mac", "service_restart", ticket).first == 409 && !next.restart_requested());
        next.stop();
        assert(!gait.moves && !gait.jogs && !gait.transitions && !drive.disarms);
    };
    run(false, false, false);
    run(true, false, false);
    run(false, true, false); // A Mac restart must not relabel an existing headset stop.
    run(true, false, true);
    run(false, false, false, true); // Fault after the acknowledgement and before shutdown.

    for (const bool managed : {false, true}) {
        Temp temp;
        ManualRig::TestGait gait;
        ManualRig::TestDevice drive(gait);
        MemoryDrive sim;
        Device &device = managed ? static_cast<Device &>(sim) : drive;
        Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
        Runtime runtime({{"assets", assets}, {"raw_dir", temp.path}, {"vision_ip", peer}},
                        device, empty, storage, managed);
        runtime.start();
        auto s = runtime.api("mac", "status", Json::object()).second;
        assert(s["service_restart_ms"].is_null() && runtime.routes().heartbeat()["SERVICE_RESTART_MS"].is_null());
        const auto ticket = request(s, Id(monotonic() * 1000));
        assert(runtime.api("mac", "service_restart", ticket).first != 200);
        assert(!runtime.routes().launcher("POST", path(ticket), peer, {}).second.at("ok").get<bool>());
        assert(!runtime.restart_requested() && !storage.locked() && storage.saved_emergency().empty());
        runtime.stop();
    }
}

// Exercise the paired headset route and the Mac's local API in one runtime.
// Only in-memory writers are available. There is no Mac supervisor.
void mode_handoff(const std::string &assets, bool report = false) {
    Temp temp;
    struct GaitFixture : ManualRig::TestGait {
        bool transition(bool regular, int initial) override {
            // Complete the two simulated service changes synchronously.
            assert(initial == (regular ? -1 : 501));
            ++transitions;
            state.low = !regular;
            state.ai = state.ready = state.sdk_authority = regular;
            state.fsm = regular ? 501 : -1;
            state.handoff_done = true;
            return true;
        }
    } gait;
    gait.allow_transition = true;
    auto &g = gait.state;
    g.known = g.ready = g.ai = g.still = g.odometry = g.sdk_authority = true;
    g.fsm = 501;
    struct Drive : ManualRig::TestDevice {
        using TestDevice::TestDevice;
        std::atomic<bool> arm_target{false};
        std::optional<Reading> poll() override {
            Reading r;
            r.body.stamp = monotonic();
            r.body.joints.emplace();
            r.body.rpy.emplace();
            r.joint_data.emplace();
            r.hand_stamp.fill(r.body.stamp);
            for (auto &side : r.finger_data)
                for (auto &slot : side.emplace().reserve)
                    slot[0] = 0x47314631u;
            r.finger_data[1]->reserve[1][1] = 1; // bridge reports stop for bit 7
            return r;
        }
        bool write(Output &out, WriteTrace &) override {
            assert(!out.hands && out.arm_sdk != backend.state.low);
            if (out.arm_sdk)
                assert(!out.lower);
            if (out.q != Arm{})
                arm_target = true;
            return true;
        }
    } drive(gait);
    Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
    const std::string peer = "192.0.2.100";
    Runtime runtime({{"assets", assets}, {"raw_dir", temp.path}, {"vision_ip", peer}}, drive,
                    [](const auto &) { return Image{}; }, storage, false);
    runtime.start();
    const auto routes = runtime.routes();
    // Replay the actual paired HTTP payloads in the Swift gate test.
    Json frames = Json::array();
    auto snapshot = [&] {
        if (report) {
            auto reply = routes.launcher("GET", "/state", peer, {});
            assert(reply.first == 200);
            frames.push_back(std::move(reply.second));
        }
    };
    auto api = [&](const std::string &action, Json body = Json::object()) {
        return runtime.api("api", "manual_" + action, body);
    };
    auto fields = [&] {
        const auto s = api("status").second;
        return Json{{"runtime_id", s.at("runtime_id")}, {"epoch", s.at("epoch")},
                    {"sample", s.at("sample")}, {"client", std::string(32, 'b')}};
    };
    auto pose = [&](const Json &h) {
        auto event = tracking_fixture::camera();
        event["ts"] = Id(monotonic() * 1000);
        if (h.at("CONTROL_PHASE") == "manual") {
            event["manual_epoch"] = h.at("CONTROL_EPOCH");
            event["manual_runtime"] = h.at("RUNTIME_ID");
        }
        routes.event(parse_vuer(Json::to_msgpack(event)));
    };
    auto select = [&](const Json &h, const std::string &verb) {
        auto path = "/cmd?c=" + verb + "." + h.at("CONTROL_EPOCH").dump() + "." + h.at("CONTROL_SAMPLE").dump();
        return routes.launcher("POST", path, peer, {}).second.at("ok").get<bool>();
    };
    until([&] { return fields()["sample"] > 1; });
    const auto idle = routes.heartbeat();
    assert(idle["VISION_INDEPENDENT"] && !idle["MAC_ONLINE"] && idle.at("MODE_CONTROL_V2"));
    assert(!select(idle, "CMD_UPPER")); // no camera observation yet
    pose(idle);
    assert(select(idle, "CMD_UPPER"));
    until([&] {
        std::this_thread::sleep_for(20ms);
        const auto h = routes.heartbeat();
        assert(h["VISION_OWNS_MODE"] && !h["START"]);
        pose(h);
        return api("status").second.at("can_takeover_vision").get<bool>();
    });
    auto mac = fields();
    mac.update(Json{{"mode", "mobile"}, {"direct", true}, {"takeover", true}});
    assert(api("mode", mac).first == 200);
    assert(!select(idle, "CMD_UPPER"));
    until([&] { return routes.heartbeat().at("VISION_CAN_TAKEOVER").get<bool>(); });
    const auto mobile = routes.heartbeat();
    assert(!mobile["VISION_OWNS_MODE"] && mobile["MANUAL_MODE"] == "mobile");
    snapshot();
    const auto previous = fields();
    pose(mobile);
    assert(select(mobile, "CMD_UPPER"));
    assert(api("keepalive", previous).second.at("error") == "stale_epoch");
    const auto upper = routes.heartbeat();
    assert(upper["VISION_OWNS_MODE"] && upper["MANUAL_MODE"] == "upper" && !upper["START"] &&
           !upper["HEAD_FOLLOW"] && !upper["MOVING"] && !upper["MAC_ONLINE"]);
    // Same headset, SDK already in FSM 501. A fresh pose in this epoch
    // switches the arm/waist lease without a service transition or walking.
    until([&] { return routes.heartbeat().at("CONTROL_SAMPLE") != upper.at("CONTROL_SAMPLE"); });
    const auto current = routes.heartbeat();
    assert(!select(current, "CMD_MOBILE")); // previous-epoch pose is insufficient
    pose(current);
    assert(select(current, "CMD_MOBILE"));
    const auto moved = routes.heartbeat();
    assert(moved.at("CONTROL_EPOCH") != current.at("CONTROL_EPOCH") && moved.at("VISION_OWNS_MODE") &&
           moved.at("MANUAL_MODE") == "mobile" && moved.at("PENDING_MODE").is_null() &&
           !moved.at("MODE_SWITCHING") && !moved.at("START") && !moved.at("HEAD_FOLLOW") &&
           !moved.at("MOVING") && moved.at("MODE_ISSUE").is_null());
    assert(!select(current, "CMD_MOBILE"));
    // Keep mode and follow separate. A command from the previous control
    // epoch must never activate the new owner, even with a live socket.
    auto start = [&](const Json &h, bool arms_only = true) {
        const std::string verb = arms_only ? "CMD_START_ARMS" : "CMD_START";
        auto path = "/cmd?c=" + verb + "." + h.at("CONTROL_EPOCH").dump() + "." + h.at("CONTROL_SAMPLE").dump();
        return routes.launcher("GET", path, peer, {}).second;
    };
    assert(!start(current).at("ok").get<bool>());
    assert(!drive.arm_target);
    auto send_tracking = [&] {
        std::this_thread::sleep_for(10ms);
        pose(routes.heartbeat());
        auto hands = tracking_fixture::hands();
        hands["ts"] = Id(monotonic() * 1000);
        routes.event(parse_vuer(Json::to_msgpack(hands)));
    };
    until([&] {
        send_tracking();
        const auto h = routes.heartbeat();
        return h["CONTROL_SAMPLE"] != moved["CONTROL_SAMPLE"] && h["CAN_VISION"] && h["TRACKING_FRESH"];
    });
    snapshot();
    const auto prepared = routes.heartbeat();
    until([&] {
        send_tracking();
        return routes.heartbeat().at("CONTROL_SAMPLE") != prepared.at("CONTROL_SAMPLE");
    });
    snapshot();
    const auto armed = report ? frames.back().at("hb") : routes.heartbeat();
    assert(armed.at("FINGER_FAULT_MASK") == 128 && armed.at("VISION_ARMS_ONLY") == true);
    assert(start(armed, false).at("ok") == false); // never silently downgrade an old client
    assert(start(armed).at("ok") == true);
    until([&] {
        send_tracking();
        auto h = routes.heartbeat();
        assert(h["START"] && !h["HEAD_FOLLOW"] && !h["MOVING"]);
        return drive.arm_target.load();
    });
    snapshot();
    assert(routes.launcher("GET", "/cmd?c=CMD_PAUSE", peer, {}).second.at("ok") == true);
    assert(!routes.heartbeat().at("START").get<bool>());
    until([&] {
        send_tracking();
        return api("status").second.at("can_takeover_vision").get<bool>();
    });
    auto back = fields();
    back.update(Json{{"mode", "mobile"}, {"direct", true}, {"takeover", true}});
    assert(api("mode", back).first == 200);
    assert(!routes.heartbeat().at("VISION_OWNS_MODE").get<bool>());
    assert(start(armed).at("ok") == false);
    // Re-selecting mobile is an explicit ownership transfer even when the
    // physical gait stays in FSM 501. No prior start may follow it across.
    // Simulated feedback holds zero after the last tracking target. Mac
    // alone must maintain the new lease until any alignment finishes.
    auto renewed = back.at("sample");
    until([&] {
        const auto live = fields();
        if (live.at("sample") != renewed) {
            assert(api("keepalive", live).first == 200);
            renewed = live.at("sample");
        }
        return routes.heartbeat().at("VISION_CAN_TAKEOVER").get<bool>();
    });
    const auto idle_mac = routes.heartbeat();
    snapshot();
    pose(idle_mac);
    assert(select(idle_mac, "CMD_MOBILE"));
    const auto idle_headset = routes.heartbeat();
    assert(idle_headset.at("VISION_OWNS_MODE") == true && idle_headset.at("START") == false);
    assert(idle_headset.at("CONTROL_EPOCH") != idle_mac.at("CONTROL_EPOCH"));
    assert(!start(armed).at("ok").get<bool>());
    assert(!routes.try_replace_tracking()); // A second 8012 connection cannot displace a paused owner.
    const auto protected_owner = routes.heartbeat();
    assert(protected_owner.at("CONTROL_EPOCH") == idle_headset.at("CONTROL_EPOCH") &&
           protected_owner.at("VISION_OWNS_MODE") && !protected_owner.at("LOCKED") &&
           protected_owner.at("TRACKING_BUSY_REJECTIONS") == 1);
    until([&] {
        std::this_thread::sleep_for(10ms);
        auto h = routes.heartbeat();
        pose(h);
        return h.at("MANUAL_READY").get<bool>();
    });
    snapshot();

    // Follow the live 8099 command and heartbeat paths, including pending
    // ownership, gait service changes and an explicit owner-only exit.
    for (const auto &choice : {std::pair{"CMD_FULL", "full"}, {"CMD_SPORT", "sport"}, {"CMD_OFF", "off"}}) {
        const auto before = routes.heartbeat();
        until([&] { return routes.heartbeat().at("CONTROL_SAMPLE") != before.at("CONTROL_SAMPLE"); });
        const auto source = routes.heartbeat();
        pose(source);
        assert(select(source, choice.first));
        assert(!select(source, choice.first));
        const bool leaving = std::string(choice.second) == "off";
        if (!leaving) {
            const auto entering = routes.heartbeat();
            assert(entering.at("PENDING_MODE") == choice.second && entering.at("VISION_OWNS_MODE") &&
                   !entering.at("MANUAL_READY") && entering.at("INITIALIZING"));
            snapshot();
        }
        until([&] {
            std::this_thread::sleep_for(15ms);
            auto h = routes.heartbeat();
            assert(!h.at("MOVING") && !h.at("START") && !h.at("HEAD_FOLLOW") && !h.at("LOCKED"));
            if (!leaving)
                pose(h);
            return h.at("MANUAL_MODE") == choice.second && !h.at("MODE_SWITCHING") &&
                   h.at("VISION_OWNS_MODE") == !leaving && (leaving || h.at("MANUAL_READY"));
        });
        snapshot();
    }
    runtime.stop();
    if (report) std::cout << frames.dump() << std::endl;
    assert(!gait.moves && !gait.jogs && gait.transitions == 2 && drive.disarms == 1);
}

// Exercise the actual runtime threads while the planner is intentionally
// blocked. This test never reads a key or opens a network connection.
void delayed_plan(const std::string &assets, bool restart) {
    Temp temp;
    ManualRig::TestGait gait;
    auto &g = gait.state;
    g.known = g.ready = g.ai = g.still = g.odometry = g.sdk_authority = true;
    g.fsm = 501;
    struct Drive : ManualRig::TestDevice {
        using TestDevice::TestDevice;
        std::optional<Reading> poll() override {
            Reading r;
            r.body.stamp = monotonic();
            r.body.joints.emplace();
            r.body.rpy.emplace();
            r.joint_data.emplace();
            return r;
        }
    } drive(gait);
    Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
    static std::atomic<bool> entered{false}, resume{false};
    entered = resume = false;
    auto waiting = [](const std::string &text, double limit) noexcept -> DeepSeekAction {
        assert(text == "前进十厘米" && limit == .2);
        entered = true;
        const double deadline = monotonic() + 2;
        while (!resume && monotonic() < deadline)
            std::this_thread::sleep_for(1ms);
        return {DeepSeekAction::Kind::move, .1, 0, 0};
    };
    Runtime runtime({{"assets", assets}, {"raw_dir", temp.path}}, drive, [](const auto &) { return Image{}; },
                    storage, restart, waiting);
    runtime.start();
    auto api = [&](const std::string &action, Json body = Json::object()) {
        return runtime.api("api", "manual_" + action, body);
    };
    auto fields = [&] {
        const auto s = api("status").second;
        return Json{{"runtime_id", s.at("runtime_id")}, {"epoch", s.at("epoch")},
                    {"sample", s.at("sample")}, {"client", std::string(32, 'b')}};
    };
    until([&] { return fields()["sample"] > 1; });
    auto mode = fields();
    mode["mode"] = "sport";
    assert(api("mode", mode).first == 200);
    until([&] { return fields()["sample"] > mode["sample"]; });
    auto request = fields();
    request.update(Json{{"instruction", "前进十厘米"}, {"max_travel_m", .2}, {"speed_m_s", .1}, {"turn_deg_s", 9}});
    assert(api("deepseek", request).first == 200);
    until([&] { return entered.load(); });
    assert(api("status").second["deepseek_pending"] && api("deepseek", request).first == 409);
    if (restart) {
        const auto s = runtime.api("mac", "status", Json::object()).second;
        assert(s.at("manual_mode") == "sport" && !s.at("can_restart"));
        Json b{{"runtime_id", s.at("runtime_id")}, {"epoch", s.at("epoch")},
               {"service_restart_ms", s.at("service_restart_ms")}, {"confirmed", true}};
        assert(runtime.api("mac", "service_restart", b).first == 200);
        until([&] { return runtime.restart_requested(); });
        assert(storage.saved_emergency() == "mac_stop");
    } else {
        assert(runtime.api("mac", "stop", Json::object()).first == 200);
    }
    assert(api("status").second["locked"]);
    resume = true;
    std::this_thread::sleep_for(40ms);
    runtime.stop();
    assert(!gait.moves);
}
#endif
enum class Miss { timeout, expired, late, consecutive, partial };
void operator_actions(const std::string &assets, Miss kind) {
    Temp temp;
    const std::string peer = "192.0.2.100";
    Json cfg{{"assets", assets}, {"raw_dir", temp.path}, {"vision_ip", peer}};
    Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
    MemoryDrive d;
    std::atomic<unsigned> attempts{0}, recovered{0};
    // Only the writer accesses the two non-atomic fields below.
    bool require_fallback = false;
    Output previous;
    d.inject = [&](Output &o, WriteTrace &trace) {
        if (require_fallback) {
            require_fallback = false;
            assert(!o.hands && o.q == previous.q && o.valid_until == previous.valid_until);
            ++recovered;
            if (kind == Miss::consecutive) {
                trace.stage = "arm_dds_timeout";
                trace.transport_timeout = true;
                return false;
            }
        }
        if (o.source == "vision" && attempts++ == 0) {
            if (kind == Miss::partial) {
                trace.stage = "right_hand_dds";
                trace.arm_published = true;
                trace.hands_published = 1;
                return false;
            }
            require_fallback = true;
            if (kind == Miss::late) {
                trace.stage = "arm_write_timeout";
                trace.arm_published = trace.late_completion = true;
                previous = o; // The new arm write returned. Never roll back to the earlier pose.
                return false;
            }
            if (kind == Miss::expired) {
                trace.stage = "command_expired";
                trace.expired_before_send = true;
                return false;
            }
            trace.stage = "arm_dds_timeout";
            trace.transport_timeout = true;
            return false;
        }
        previous = o;
        if (o.source == "return")
            assert(!o.hands);
        return true;
    };
    auto empty = [](const std::string &) { return Image{}; };
    Runtime runtime(cfg, d, empty, storage, false);
    runtime.start();
    auto routes = runtime.routes();
    auto hb = routes.heartbeat;
    auto send = [&] {
        routes.event(tracking_fixture::camera());
        routes.event(tracking_fixture::hands());
    };
    auto post = [&](const std::string &cmd) {
        return routes.launcher("POST", "/cmd?c=" + cmd, peer, {}).second;
    };
    auto current = [&](const std::string &cmd) {
        auto h = hb();
        return cmd + "." + h.at("CONTROL_EPOCH").dump() + "." + h.at("CONTROL_SAMPLE").dump();
    };
    until([&] { return hb()["READY"] == true; });
    assert(routes.command("CMD_ESTOP").at("ok") == false);
    send();
    assert(routes.command(current("CMD_START"))["ok"] == true);
    until([&] {
        send();
        std::this_thread::sleep_for(8ms);
        auto h = hb();
        return h["LOCKED"] == true || (attempts > 1 && h["CAN_SET_HOME"] == true);
    });
    auto summary = hb();
    if (kind == Miss::partial || kind == Miss::consecutive) {
        assert(summary["LOCKED"] == true && summary["START"] == false && summary["CAN_RESUME"] == false);
        assert(summary["WRITE_FAULTS"] == 1 && summary["WRITE_SKIPS"] == int(kind == Miss::consecutive));
        assert(summary["FIRST_WRITE_FAULT"]["hands_published"] == int(kind == Miss::partial));
        return;
    }
    assert(recovered == 1 && summary["WRITE_SKIPS"] == int(kind == Miss::timeout));
    assert(summary["EXPIRED_SKIPS"] == int(kind == Miss::expired));
    assert(summary["LATE_WRITES"] == int(kind == Miss::late));
    assert(summary["FALLBACK_WRITES"] == int(kind != Miss::expired));
    assert(summary["LOCKED"] == false && summary["WRITE_FAULTS"] == 0 && summary["START"] == true);
    if (kind != Miss::timeout)
        return;
    auto ticket = current("CMD_SET_HOME");
    auto old_return = current("CMD_PAUSE_HOME");
    assert(routes.command(ticket).at("ok") == false);
    auto reply = post(ticket);
    assert(reply.at("ok") == true && reply.at("home_revision") == 1);
    assert(post(ticket).at("ok") == false);
    until([&] { return hb().at("HOME_SAVING") == false; });
    assert(hb()["HOME_REVISION"] == 1 && hb()["HOME_CUSTOM"] == true && storage.custom_home() == Json(Arm{}));
    assert(post(old_return)["ok"] == false && hb()["START"] == true);
    assert(post("CMD_ESTOP")["ok"] == true);
    auto stopped = hb();
    assert(stopped["START"] == false && stopped["LOCKED"] == true && stopped["ESTOP_SOURCE"] == "vision");
    assert(post(ticket).at("ok") == false && post(current("CMD_PAUSE_HOME"))["ok"] == false);
    until([&] { return hb().at("CAN_RESUME") == true; });
    assert(post(current("CMD_RESUME"))["ok"] == true && hb()["START"] == false);
    const auto standby = hb();
    routes.replace_tracking();
    assert(hb()["LOCKED"] == false && hb()["CONTROL_EPOCH"] != standby["CONTROL_EPOCH"]);
    assert(hb()["TRACKING_REPLACEMENTS"] == 1 && hb()["TRACKING_REPLACEMENT_STOPS"] == 0);
    // A hold can remain physically confirmed across a handoff. A new command
    // must still refer to a feedback sample taken after the handoff.
    until([&] {
        auto ready = hb();
        return ready["HOLD_CONFIRMED"] == true && ready["CONTROL_SAMPLE"] != standby["CONTROL_SAMPLE"];
    });
    send();
    assert(routes.command(current("CMD_START"))["ok"] == true);
    until([&] {
        send();
        std::this_thread::sleep_for(8ms);
        return hb()["CAN_SET_HOME"] == true;
    });
    const auto stale = current("CMD_PAUSE_HOME");
    routes.replace_tracking();
    auto takeover = hb();
    assert(takeover["TRACKING_REPLACEMENTS"] == 2 && takeover["TRACKING_REPLACEMENT_STOPS"] == 1);
    assert(takeover["LOCKED"] == true && takeover["START"] == false && takeover["RETURNING"] == false);
    assert(takeover["ESTOP_SOURCE"] == "vision" && takeover["TRACKING_FRESH"] == false);
    assert(post(stale)["ok"] == false);
    until([&] { return hb()["CAN_RESUME"] == true; });
    auto stale_resume = current("CMD_RESUME");
    routes.replace_tracking();
    assert(post(stale_resume)["ok"] == false && hb()["LOCKED"] == true);
    until([&] { return hb()["CAN_RESUME"] == true; });
    assert(post(current("CMD_RESUME"))["ok"] == true);
    until([&] { return hb()["HOLD_CONFIRMED"] == true; });
    assert(!hb()["TRACKING_FRESH"].get<bool>() && hb()["CAN_PAUSE_HOME"] == false);
    send();
    until([&] { return hb()["CAN_PAUSE_HOME"] == true; });
    assert(post(current("CMD_PAUSE_HOME"))["ok"] == true);
    assert(hb()["RETURNING"] == true && hb()["START"] == false);
    auto lease = hb();
    assert(lease["RETURN_HEAD_SUPPORTED"] == true);
    auto pose = tracking_fixture::camera();
    pose["return_runtime"] = lease["RUNTIME_ID"];
    pose["return_epoch"] = lease["CONTROL_EPOCH"];
    for (int i = 0; i < 12; ++i) {
        std::this_thread::sleep_for(30ms);
        pose["ts"] = 1000 + i * 30;
        routes.event(parse_vuer(Json::to_msgpack(pose)));
    }
    assert(hb()["RETURN_HEAD_FRAMES"] == 12 && hb()["RETURNING"] == true);
    routes.replace_tracking();
    pose["ts"] = 1600;
    routes.event(parse_vuer(Json::to_msgpack(pose)));
    assert(hb()["TRACKING_FRESH"] == false);
    assert(hb()["TRACKING_REPLACEMENT_STOPS"] == 2 && hb()["ESTOP_SOURCE"] == "vision");
    assert(hb()["RETURNING"] == false && hb()["LOCKED"] == true);
    runtime.stop();
    Storage next(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000001");
    Runtime restart(cfg, d, empty, next, false);
    restart.start();
    auto after = restart.routes().heartbeat();
    assert(after["HOME_CUSTOM"] == true && after["HOME_AVAILABLE"] == true && after["START"] == false);
    restart.stop();
}
void check(std::string assets, bool enabled, bool targets, bool interrupt, bool check_return = false,
           bool empty_recording = false, bool automatic = false, bool fail_first_write = false,
           bool mac_activate = false) {
    Temp temp;
    MemoryDrive d;
    d.go = !interrupt;
    d.fail_first_write = fail_first_write;
    Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
    if (check_return)
        storage.save_home(Arm{});
    auto jpeg = std::make_shared<const Bytes>(
        Bytes{255, 216, 255, 192, 0, 11, 8, 4, 56, 7, 128, 1, 1, 17, 0, 255, 217});
    Json cfg{{"assets", assets},
             {"vision_ip", "192.0.2.100"},
             {"raw_dir", temp.path},
             {"dataset_dir", temp.path},
             {"task", "test"},
             {"n17_enabled", enabled},
             {"n17_targets", targets},
             {"n17_stats", "config/n17_stats.json"}};
    if (targets && !interrupt && !automatic) {
        cfg["mac_stop_only"] = false;
        cfg["vision_independent"] = false;
    }
    cfg["calibrated_hand_ranges"] = Json(12, Json::array({0., 1.}));
    std::atomic<bool> supported_hold{false};
    std::atomic<bool> progressed{false};
    Hands fingers{Fingers{.8, .8, 0., .15, .04, .05}, Fingers{0., 0., .8, .65, .06, .07}};
    Arm received{};
    std::unique_ptr<Motion> kinematics;
    if (mac_activate) {
        // Normal and reversed spans, with thumb limits from the PC2 profile.
        cfg["calibrated_hand_ranges"] = {
            {0., 1.45}, {0., .55}, {.7, 1.}, {0., 1.}, {.2, .8}, {.2, .8},
            {1.45, 0.}, {.55, 0.}, {1., .7}, {1., 0.}, {.2, .8}, {.2, .8}};
        d.feedback = [&](Reading &r) { r.fingers = fingers; };
        kinematics = std::make_unique<Motion>(assets);
        d.inject = [&](Output &out, WriteTrace &) {
            // The real runtime must turn the ramp into fresh effort at
            // each output pose, including the post-expiry hold.
            const auto gravity = kinematics->gravity(out.q).get<Arm>();
            for (size_t j = 0; j < gravity.size(); ++j)
                assert(std::abs(out.effort[j] - gravity[j] * out.gravity_scale) < 1.e-9);
            if (out.source == "hold" && d.commands > 0 && out.gravity_scale == 1.) {
                assert(!out.hands && out.q == Arm{} && distance(out.effort, Arm{}) > .001);
                supported_hold = true;
            }
            if (out.source == "api") {
                assert(out.q[0] >= 0 && out.q[0] <= .02 && out.q[7] >= 0 && out.q[7] <= .05f + 1e-9);
                assert(distance(out.q, received) <= .35 * .05 + 1e-9);
                if (!out.hands) {
                    assert(progressed && out.q == received);
                    return true;
                }
                received = out.q;
                // Ring and pinky keep feedback, despite their nonzero calibration minima.
                const Hands expected{Fingers{1., 1., 0., .25, .04, .05}, Fingers{0., 0., 1., .75, .06, .07}};
                bool reached = true;
                for (size_t hand = 0; hand < 2; ++hand)
                    for (size_t j = 0; j < 6; ++j) {
                        const double delta = out.hands->at(hand)[j] - fingers[hand][j];
                        assert(std::abs(delta) <= .05 + 1e-9);
                        if (j >= 4)
                            assert(std::abs(delta) < 1e-12);
                        if (std::abs(out.hands->at(hand)[j] - expected[hand][j]) > 1e-12)
                            reached = false;
                    }
                fingers = *out.hands;
                if (out.q[7] > .03 && reached)
                    progressed = true;
                ++d.commands;
            }
            return true;
        };
    }
    if (empty_recording)
        cfg["converter"] = "/usr/bin/true"; // Would falsely report success if invoked.
    Runtime runtime(cfg, d, [&](const auto &name) {
        if (empty_recording) {
            assert(name == "full" || name == "left_full" || name == "right_full");
            return Image{};
        }
        return Image{monotonic(), jpeg};
    }, storage, false);
    runtime.start();
    const auto routes = runtime.routes();
    auto status = [&] { return runtime.api("mac", "status", Json::object()).second; };
    auto model = [&](std::string path, Json payload = Json::object()) {
        return runtime.api("api", "n17_" + path, payload);
    };
    assert(runtime.api("mac", "n17_observation", {}).first == 403);
    until([&] { return status()["ready"] == true; });
    if (!targets || interrupt || automatic) {
        auto hb = routes.heartbeat();
        assert(hb["MAC_STOP_ONLY"] == true && hb["G1_SUPERVISED"] == true && hb["MAC_ESTOP"] == false);
        assert(hb["MAC_ONLINE"] == false && hb["VISION_INDEPENDENT"] == true && hb["CONTROL_PHASE"] == "vision");
        assert(runtime.api("mac", "supervise", Json::object()).first == 403);
        assert(hb["AUTO_API"] == true && status()["api_available"] == false);
        auto s = status();
        assert(runtime.api("api", "target", {{"epoch", s["epoch"]}, {"sample", s["sample"]},
                                             {"seq", 1}, {"q", s["q"]}}).second["error"] == "api_unavailable");
    }
    if (!enabled) {
        assert(model("observation").first == 404);
        return;
    }
    if (!targets) {
        assert(model("observation").second.at("shadow_only") == true);
        assert(model("target").first == 403 && d.writes == 0);
        return;
    }
    auto mac = [&](std::string action, std::string mode = "") {
        Json b{{"epoch", status()["epoch"]}, {"supervisor", std::string(32, 'a')}};
        if (!mode.empty())
            b["mode"] = mode;
        assert(runtime.api("mac", action, b).first == 200);
    };
    auto heartbeat = [&] {
        assert(runtime.api("mac", "heartbeat", {{"supervisor", std::string(32, 'a')}}).first == 200);
    };
    if (!interrupt && !automatic) {
        mac("supervise");
        mac("mode", "vision");
    }
    auto sample = status().at("sample");
    until([&] { return sample != status().at("sample"); });
    auto command = [&](const std::string &verb) {
        auto s = status();
        return routes.command(verb + "." + s["epoch"].dump() + "." + s["sample"].dump()).at("ok").get<bool>();
    };
    auto send = [&](const Json &msg) { routes.event(parse_vuer(Json::to_msgpack(msg))); };
    auto head = tracking_fixture::camera();
    auto bad_head = head;
    bad_head["value"]["camera"]["matrix"][0] = -1;
    const auto hands = tracking_fixture::hands();
    const auto bad_hand = tracking_fixture::collapsed();
    if (mac_activate) {
        // A Mac console requests the one-time activation without any headset
        // tracking. The arms activate, hold and become API-available.
        assert(status()["can_activate_arms"] == true && status()["runtime_ready"] == false);
        assert(runtime.api("mac", "activate", Json::object()).first == 200);
        assert(status()["activation_pending"] == true);
        assert(runtime.api("mac", "activate", Json::object()).first == 200); // idempotent
        until([&] { return d.switching.load(); });
    } else {
        // Valid wire format alone must not start the mode switcher or enable even hold writes.
        send(head);
        send(bad_hand);
        assert(status()["vision_online"] == false && !command("CMD_START"));
        send(bad_head);
        send(hands);
        assert(status()["vision_online"] == false && !command("CMD_START"));
        assert(!d.switching && d.writes == 0);
        send(head);
        send(hands);
        assert(command("CMD_START"));
        until([&] { return d.switching.load(); });
    }
    if (interrupt) {
        assert(runtime.api("mac", "stop", Json::object()).first == 200);
        d.go = true;
        until([&] { return status().at("fatal") == true; });
        assert(d.writes == 0);
        return;
    }
    until([&] { return d.writes > 0; });
    if (fail_first_write) {
        // Subsequent hold writes succeed but must not clear the original fault or unlock control.
        until([&] { return d.writes > 1; });
        const auto s = status();
        assert(s.at("reason") == "writer_failed" && s.at("locked") == true);
        const auto hb = routes.heartbeat();
        assert(hb.at("WRITE_FAULTS") == 1 && hb.at("LAST_WRITE_FAULT") == "arm_dds");
        const auto &fault = hb.at("FIRST_WRITE_FAULT");
        assert(fault.at("stage") == "arm_dds" && fault.at("source") == "hold");
        assert(fault.at("elapsed_ms").is_number() && fault.at("elapsed_ms").get<double>() >= 0);
        assert(fault.at("target_q") == Json(Arm{}) && fault.at("measured_q") == Json(Arm{}));
        assert(fault.at("repeat") == false);
        return;
    }
    if (empty_recording) {
        auto snapshot = [&] { return routes.launcher("GET", "/state", "127.0.0.1", {}).second; };
        until([&] { return status()["runtime_ready"] == true; });
        assert(routes.command("CMD_RECORD_TOGGLE").at("ok") == true);
        assert(snapshot()["recording"] == true);
        send(head);
        send(hands);
        std::this_thread::sleep_for(50ms);
        assert(routes.command("CMD_RECORD_TOGGLE").at("ok") == true);
        until([&] { return snapshot()["last_convert"].is_object(); });
        auto done = snapshot();
        assert(done["managed"] == "manual" && done["record_frames"] == 0 &&
               done["error"] == "episode_no_front" && done["last_convert"]["skipped"] == true &&
               done["last_convert"]["ok"] == false && done["raw_episodes"] == 0);
        return;
    }
    if (check_return) {
        // Return has no IK loop. A new degenerate frame must still stop the path immediately.
        send(head);
        send(hands);
        until([&] { return status()["can_pause_home"] == true; });
        assert(!command("CMD_PAUSE_HOME")); // An IPC client cannot request a headset return.
        auto state = status();
        auto path = "/cmd?c=CMD_PAUSE_HOME." + state["epoch"].dump() + "." + state["sample"].dump();
        assert(routes.launcher("POST", path, "192.0.2.100", {}).second["ok"] == true &&
               status()["returning"] == true);
        send(bad_hand);
        auto interrupted = status();
        assert(interrupted["returning"] == false && interrupted["locked"] == false &&
               interrupted["return_state"] == "interrupted" && interrupted["vision_online"] == false);
        assert(routes.heartbeat()["LAST_RETURN_INTERRUPTION"] == "invalid_tracking");
        assert(!command("CMD_START"));
        assert(routes.launcher("POST", path, "192.0.2.100", {}).second["ok"] == false);
        send(head);
        send(hands);
        const auto after = status()["sample"];
        until([&] { return after != status()["sample"] && status()["hold_confirmed"] == true; });
        assert(status()["returning"] == false && status()["vision_following"] == false);
        // The first reacquired pair starts a new tracking interval. Supply
        // another real pair from within that interval before requesting motion.
        for (std::string verb : {"CMD_PAUSE_MODEL", "CMD_PAUSE_SIDES"}) {
            send(head);
            send(hands);
            until([&] { return routes.heartbeat().at(verb == "CMD_PAUSE_MODEL" ?
                                                       "CAN_PAUSE_MODEL" : "CAN_PAUSE_SIDES") == true; });
            const auto s = status();
            const auto msg = verb + "." + s["epoch"].dump() + "." + s["sample"].dump();
            const auto endpoint = "/cmd?c=" + msg;
            assert(!routes.command(msg).at("ok"));
            assert(routes.launcher("POST", endpoint, "192.0.2.100", {}).second.at("ok"));
            assert(!routes.launcher("POST", endpoint, "192.0.2.100", {}).second.at("ok"));
            assert(status()["returning"] && !status()["vision_following"]);
            assert(routes.command("CMD_PAUSE").at("ok"));
            until([&] { return status()["hold_confirmed"] && !status()["returning"]; });
            assert(status()["return_state"] == "cancelled");
        }
        send(head);
        send(hands);
        assert(command("CMD_START") && status()["vision_following"] == true);
        return;
    }
    if (automatic) {
        if (!mac_activate)
            assert(routes.command("CMD_PAUSE").at("ok") == true);
        until([&] { return status()["api_available"] == true; });
    } else {
        mac("mode", "hold");
        until([&] {
            heartbeat();
            return status()["can_select_api"] == true;
        });
        mac("mode", "api");
    }
    auto observation = [&] {
        Reply r;
        until([&] {
            r = model("observation");
            return r.first == 200;
        });
        auto &obs = r.second;
        assert(obs.at("target_supported") == true && obs.at("shadow_only") == false);
        Json payload;
        for (auto field : {"runtime_id", "epoch", "sample", "image_id", "schema"})
            payload[field] = obs.at(field);
        std::array<double, 26> row{};
        row[0] = .02;
        row[14] = .02;
        payload["format"] = "absolute_rad";
        payload["actions"] = Json(16, Json(row));
        return payload;
    };
    auto a = observation();
    assert(model("prediction", a).second["executed"] == false && d.commands == 0);
    a["seq"] = 1;
    auto invalid = a;
    invalid["image_id"] = std::string(64, 'f');
    assert(model("target", invalid).second["error"] == "unknown_observation");
    invalid = a;
    invalid["actions"][0][6] = .45; // left elbow: in-percentile, beyond .40 rad
    auto large = model("target", invalid);
    assert(large.second.at("error") == "target_too_far" && large.second.at("step") == 0);
    assert(large.second.at("selected_joint") == "left_elbow_joint" && large.second.at("limit_rad") == .40);
    if (mac_activate) {
        // Exercise every possible selected horizon step, including a lower
        // bound whose float encoding is slightly less than the JSON limit.
        for (auto &row : a["actions"]) {
            for (int j : {14, 20}) {
                row[j] = 1.45f;
                row[j + 1] = .55f;
                row[j + 2] = .7f;
                row[j + 3] = .25f;
            }
        }
        auto rejected = [&](int col, double rad, const char *reason) {
            auto bad = a;
            for (auto &row : bad["actions"])
                row[col] = rad;
            auto response = model("target", bad);
            assert(response.first == 400 && response.second.at("error") == reason);
        };
        for (int j : {14, 20}) {
            rejected(j, std::nextafter(1.45, 2.), "invalid_finger");
            rejected(j + 1, std::nextafter(.55, 1.), "invalid_finger");
            rejected(j + 2, std::nextafter(.7f, 0.f), "invalid_finger");
            rejected(j + 3, std::nextafter(1.f, 2.f), "invalid_finger");
            rejected(j, std::nextafter(1.45f, 2.f), "out_of_distribution");
        }
        rejected(14, std::numeric_limits<double>::quiet_NaN(), "invalid_prediction");
        rejected(21, std::numeric_limits<double>::infinity(), "invalid_prediction");
        a = Json::parse(a.dump()); // Same JSON round trip as the native client.
        auto last = a;
        last["actions"][15][21] = std::nextafter(.55, 1.);
        assert(model("target", last).second.at("error") == "invalid_finger");
        last = a;
        last["actions"][15][6] = .45;
        auto future = model("target", last);
        assert(future.second.at("error") == "target_too_far" && future.second.at("step") == 15);
        auto later = a;
        for (int i = 1; i < 16; ++i)
            later["actions"][i][6] = .45;
        std::this_thread::sleep_for(65ms);
        const auto rejection = model("target", later);
        assert(rejection.second.at("error") == "target_too_far" && rejection.second.at("step") > 0);
        assert(rejection.second.at("selected_joint") == "left_elbow_joint");
        assert(rejection.second.at("selected_delta_rad") > rejection.second.at("limit_rad"));
        // The delayed right-arm target occurs after the step selected at admission.
        for (int i = 8; i < 16; ++i)
            a["actions"][i][1] = .05;
    }
    assert(d.commands == 0);
    const auto ack = model("target", a);
    assert(ack.second.at("accepted") == true && ack.second.at("hands") == true);
    if (mac_activate)
        assert(ack.second.at("step") < 8);
    assert(model("target", a).second.at("error") == (automatic ? "stale_epoch" : "replay"));
    until([&] { return d.commands > 0; });
    if (mac_activate)
        until([&] { return progressed.load(); });
    auto expired = observation();
    expired["seq"] = 2;
    // The relaxed N1.7 sample window outlives the 1.2 s legacy supervision
    // lease. Keep renewing the lease while the observation ages out.
    if (!automatic) {
        for (int i = 0; i < 260; ++i) {
            std::this_thread::sleep_for(10ms);
            heartbeat();
        }
    } else {
        std::this_thread::sleep_for(2600ms);
    }
    assert(model("target", expired).first == 409);
    until([&] { return status()["reason"] == "api_timeout"; });
    if (mac_activate)
        until([&] { return supported_hold && status()["api_available"] == true; });
    if (automatic)
        assert(status()["mode"] == "vision" && status()["mac_online"] == false);
}
// Follow the emitted targets with a one-poll delay. A dropped hand must revoke
// both the active preset and the high-rate repeat, even if the API stays idle.
void presets(const std::string &assets) {
    Temp temp;
    MemoryDrive d;
    Storage storage(temp.path, std::string(64, 'a'), "81234567-0123-41ab-8389-000000000000");
    Json cfg{{"assets", assets}, {"raw_dir", temp.path}, {"vision_ip", "192.0.2.100"}};
    Arm arm{};
    arm[2] = .09;
    arm[9] = -.12;
    Hands positions{};
    for (auto &hand : positions)
        hand.fill(.6);
    std::atomic<bool> have_both{false}, returning_to_sides{false};
    bool valid_input = false;
    d.feedback = [&](Reading &r) {
        r.body.q = arm;
        r.fingers = positions;
        valid_input = have_both;
        if (!valid_input)
            r.hand_stamp[1] = -INFINITY;
    };
    d.inject = [&](Output &o, WriteTrace &) {
        assert(distance(arm, o.q) <= .35 * .05 + 1e-9);
        arm = o.q;
        if (o.source != "api") {
            assert(!o.hands);
            return true;
        }
        if (returning_to_sides) {
            assert(!o.hands); // A power-off pose must not release a grasp.
        } else {
            assert(valid_input && o.hands);
            for (size_t side = 0; side < 2; ++side)
                for (size_t j = 0; j < 6; ++j) {
                    const double delta = positions[side][j] - (*o.hands)[side][j];
                    assert(delta >= 0 && delta <= .05 + 1e-9);
                }
            positions = *o.hands;
        }
        ++d.commands;
        return true;
    };
    Runtime rt(cfg, d, [](const auto &) { return Image{}; }, storage, false);
    auto status = [&] { return rt.api("mac", "status", Json::object()).second; };
    auto request = [&](const char *preset) {
        auto s = status();
        return Json{{"epoch", s.at("epoch")}, {"sample", s.at("sample")}, {"preset", preset}};
    };
    rt.start();
    until([&] { return status()["can_activate_arms"] == true; });
    assert(rt.api("mac", "activate", Json::object()).first == 200);
    until([&] { return status()["api_available"] == true; });
    auto model = request("model");
    assert(rt.api("mac", "move", model).first == 403);
    assert(rt.api("api", "move", model).second.at("error") == "hand_feedback_expired");
    have_both = true;
    until([&] { return status()["hand_right"].is_array(); });
    model = request("model");
    auto mixed = model;
    mixed["q"] = Arm{};
    assert(rt.api("api", "move", mixed).first == 400);
    assert(rt.api("api", "move", request("unknown")).first == 400);
    assert(d.commands == 0);
    assert(rt.api("api", "move", model).second.at("moving") == true);
    until([&] { return d.commands > 2; });
    have_both = false;
    until([&] { return status()["reason"] == "hand_feedback_expired"; });
    const auto stopped = d.commands.load();
    have_both = true;
    until([&] {
        auto s = status();
        return s["api_available"] == true && s["hand_right"].is_array();
    });
    assert(d.commands == stopped);
    assert(status()["model_reset_pending"] == true);
    assert(rt.api("api", "move", request("model")).first == 200);
    until([&] { return status()["reason"] == "api_move_done"; });
    auto done = status();
    assert(done["moving"] == false && done["hold_confirmed"] == true);
    assert(done["move_preset"] == "model" && done["model_reset_pending"] == false);
    assert(done["hand_left"] == Json(Fingers{}) && done["hand_right"] == Json(Fingers{}));
    assert(done["q"][2] == -.015 && done["q"][9] == .015);
    assert(done["q"][0] == -.055 && done["q"][7] == -.055);
    returning_to_sides = true;
    const auto completed = d.commands.load();
    until([&] { return status()["sample"] != done["sample"]; });
    assert(rt.api("api", "move", request("sides")).first == 200);
    until([&] { return d.commands > completed; });
    assert(rt.api("mac", "stop", Json::object()).second.at("locked") == true);
    assert(rt.api("api", "move", request("sides")).first == 409);
    rt.stop();
}
} // namespace
int main(int argc, char **argv) {
#ifndef G1_WITH_DDS
    if (argc == 3 && std::string(argv[2]) == "--handoff-json") {
        mode_handoff(argv[1], true);
        return 0;
    }
#endif
    assert(argc == 2);
    hand_feedback_window();
#ifndef G1_WITH_DDS
    service_restart(argv[1]);
    mode_handoff(argv[1]);
    delayed_plan(argv[1], false);
    delayed_plan(argv[1], true);
#endif
    presets(argv[1]);
    for (auto miss : {Miss::timeout, Miss::expired, Miss::late, Miss::consecutive, Miss::partial})
        operator_actions(argv[1], miss);
    std::cerr << "variant 1 (shadow)" << std::endl;
    check(argv[1], false, false, false);
    std::cerr << "variant 2 (enabled, no targets)" << std::endl;
    check(argv[1], true, false, false);
    std::cerr << "variant 3 (interrupt)" << std::endl;
    check(argv[1], true, true, true);
    std::cerr << "variant 4 (legacy targets)" << std::endl;
    check(argv[1], true, true, false);
    std::cerr << "variant 5 (return)" << std::endl;
    check(argv[1], true, true, false, false, false, true);
    std::cerr << "variant 6 (empty recording)" << std::endl;
    check(argv[1], true, true, false, true);
    std::cerr << "variant 7 (first write fault)" << std::endl;
    check(argv[1], true, true, false, false, true);
    std::cerr << "variant 8" << std::endl;
    check(argv[1], true, true, false, false, false, true, true);
    std::cerr << "variant 9 (mac activation)" << std::endl;
    check(argv[1], true, true, false, false, false, true, false, true);
    std::cout << "Simulated presets, mode switching, N1.7 shadow, plan execution and expiration verified\n";
}
