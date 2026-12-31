#include "g1/deepseek.hpp"
#include "g1/vision.hpp"
#include "manual_fixture.hpp"
#include "tracking_fixture.hpp"
#include <cassert>

#ifndef G1_WITH_DDS
using namespace g1;
namespace {
using Kind = DeepSeekAction::Kind;
const Json instruction{{"instruction", "前进十厘米，左转五度"}, {"speed_m_s", .12}, {"turn_deg_s", 9},
                       {"max_travel_m", .2}};
void camera(ManualRig &r, double z = 0, bool hands = true) {
    auto frame = tracking_fixture::camera();
    frame["ts"] = static_cast<Id>(std::round(r.t * 1000));
    frame["value"]["camera"]["matrix"][14] = z;
    if (r.c.status(r.t)["mode"] == "manual") {
        frame["manual_epoch"] = r.c.epoch();
        frame["manual_runtime"] = r.fields()["runtime_id"];
    }
    assert(r.c.headset_frame(frame, r.t, r.t));
    if (hands)
        r.c.pulse(r.t, true, r.t);
}
bool headset(ManualRig &r, const char *action, Id sample = 0) {
    return r.c.headset_command(action, r.c.epoch(), sample ? sample : r.fields()["sample"].get<Id>(),
                               r.t, r.device, &r.reading);
}
void solve(ManualRig &r, double thumb = 0) {
    Output target;
    target.q[0] = .05;
    target.hands.emplace();
    (*target.hands)[0][0] = .05;
    (*target.hands)[1][1] = thumb;
    assert(r.c.vision(r.c.epoch(), target, r.t, r.t));
}
void follow(ManualRig &r) {
    const auto mode = r.status().at("mode").get<std::string>();
    if (mode == "full")
        for (int i = 0; i < 18; ++i)
            r.tick();
    camera(r);
    assert(!headset(r, "CMD_START") && r.c.status(r.t)["vision_start_issue"] == "takeover_required");
    assert(headset(r, mode == "full" ? "CMD_FULL" : mode == "upper" ? "CMD_UPPER" : "CMD_MOBILE"));
    r.tick();
    camera(r);
    assert(headset(r, "CMD_START"));
    r.tick();
    camera(r);
    solve(r);
}
void walk(ManualRig &r) {
    follow(r);
    assert(headset(r, "CMD_HEAD_ON"));
    for (int i = 0; i < 3; ++i) {
        r.tick();
        camera(r, -.012 * i);
        solve(r);
    }
    assert(r.gait.forward == 1 && r.gait.jogs == 1 && r.gait.speed <= .15);
    const auto hb = vision_state(r.c.status(r.t), Json{{"ready",true}}).at("hb");
    assert(hb["MANUAL_MODE"] == "mobile" && hb["HEAD_FOLLOW"] && hb["START"] && hb["CAN_VISION"] &&
           !hb["INITIALIZING"] && hb["VISION_OWNS_MODE"] && hb["MANUAL_READY"] && hb["MODE_CONTROL_V2"]);
}
void targets() {
    for (auto mode : {"upper", "mobile", "full", "sport"}) {
        ManualRig r(mode);
        Arm q{};
        q[0] = .10;
        const auto send = [&] (Id n) { return r.request("manual_target", {{"seq", n}, {"q", q}}).first; };
        if (std::string(mode) == "sport") {
            assert(send(1) == 409);
            continue;
        }
        assert(send(1) == 200);
        r.tick();
        assert(r.last.q[0] > 0 && r.last.q[0] < .01);
        assert(send(1) == 409);
        q[0] = .4;
        assert(send(2) == 409);
        for (int i = 0; i < 9; ++i)
            r.tick();
        const auto held = r.last.q;
        assert(held[0] < .10 && r.request("manual_keepalive").first == 200);
        r.tick();
        assert(r.last.q == held);
        if (r.last.lower)
            assert((*r.last.lower)[3] == .2);
    }
}
void tracking() {
    for (auto mode : {"upper", "mobile", "full"}) {
        ManualRig r(mode);
        assert(!headset(r, "CMD_START"));
        follow(r);
        auto e = r.c.epoch();
        // A delayed preset request must never pause or take over a manual session.
        const auto hb = vision_state(r.c.status(r.t), Json{{"ready", true}}).at("hb");
        for (const auto *verb : {"CMD_PAUSE_HOME", "CMD_PAUSE_MODEL", "CMD_PAUSE_SIDES"}) {
            assert(!hb.at(std::string("CAN_") + (verb + 4)).get<bool>());
            assert(!r.c.command(verb, e, r.fields()["sample"], r.t));
            assert(r.c.following() && r.c.epoch() == e);
        }
        for (auto verb : {"CMD_MOBILE", "CMD_UPPER", "CMD_FULL", "CMD_SPORT", "CMD_OFF"})
            assert(!headset(r, verb) && r.c.epoch() == e && r.c.following());
        if (std::string(mode) != "mobile")
            assert(!headset(r, "CMD_HEAD_ON"));
        assert(r.request("manual_vla", {{"enabled", true}}).first == 409);
        r.tick();
        assert(r.last.q[0] > 0 && r.last.hands && (*r.last.hands)[0][0] > 0);
        assert(r.last.lower.has_value() == (std::string(mode) == "full"));
        if (r.last.lower)
            assert((*r.last.lower)[3] == .2);
        const Id old = r.fields()["sample"];
        assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
        assert(!r.c.following() && r.c.epoch() == e);
        r.tick();
        assert(!r.last.hands);
        camera(r);
        assert(!headset(r, "CMD_START", old));
        assert(headset(r, "CMD_START"));
        assert(!r.c.vision(e, Output{}, r.t - .02, r.t));
        for (int i = 0; i < 10; ++i)
            r.tick();
        assert(!r.c.following());
    }
    ManualRig a("mobile");
    walk(a);
    assert(!a.c.headset_command("CMD_HEAD_OFF", a.c.epoch() - 1, a.fields()["sample"], a.t, a.device, &a.reading));
    assert(a.status()["head_follow"] && a.gait.state.moving);
    assert(a.request("manual_move", {{"distance_m", .1}, {"yaw_deg", 0}}).first != 200);
    assert(a.request("manual_deepseek", instruction).first != 200);
    const Id old = a.fields()["sample"];
    assert(headset(a, "CMD_HEAD_OFF"));
    assert(!a.gait.state.moving && a.c.following() && !headset(a, "CMD_HEAD_ON", old));
    a.tick();
    camera(a);
    solve(a);
    assert(headset(a, "CMD_HEAD_ON"));
    a.c.pulse(a.t, false, a.t, true);
    assert(!a.status()["head_follow"] && !a.c.following());
    ManualRig b("mobile");
    walk(b);
    for (int i = 0; i < 6; ++i)
        b.tick();
    assert(!b.gait.state.moving && !b.status()["head_follow"]);
    ManualRig c("mobile");
    walk(c);
    assert(c.c.handle("mac", "stop", Json::object(), c.t).first == 200);
    assert(c.status()["locked"] && !c.gait.state.moving && !c.c.following());
    c.tick();
    camera(c);
    assert(!headset(c, "CMD_MOBILE") && !headset(c, "CMD_HEAD_ON"));
    ManualRig d("mobile");
    walk(d);
    d.gait.state.ready = d.gait.state.odometry = false;
    d.tick();
    assert(!d.c.following() && !d.gait.state.moving);
    ManualRig f("mobile");
    for (int i = 0; i < 32; ++i) {
        f.tick();
        if (!f.status()["ready"].get<bool>())
            break;
        camera(f);
    }
    assert(!f.status()["ready"]); // A camera never renews someone else's lease.
    ManualRig independent("mobile");
    follow(independent);
    for (int i = 0; i < 60; ++i) {
        independent.tick();
        camera(independent);
        solve(independent);
        assert(independent.c.following() && independent.status()["ready"]);
    }
}
void headset_finger_fault() {
    ManualRig r("mobile");
    walk(r);
    const auto epoch = r.c.epoch();
    // Let the commanded right thumb advance while its encoder remains at zero.
    // Leave a smaller error on a healthy axis to distinguish hold from replay.
    for (int i = 0; i < 20 && r.c.following(); ++i) {
        r.reading.fingers[1][1] = 0;
        r.reading.fingers[0][0] = .01;
        const auto measured = r.reading.fingers;
        const auto previous = r.last;
        r.tick();
        if (!r.c.following()) {
            assert(previous.hands && (*previous.hands)[1][1] > .22);
            assert(r.last.q == previous.q && r.last.waist == previous.waist);
            // The DDS writer only sends stop bits in a hand packet.
            assert(r.last.hands == measured && r.last.finger_stops == (1u << 7));
            break;
        }
        camera(r, -.024);
        solve(r, .7);
    }
    assert(!r.c.following() && !r.gait.state.moving && r.c.epoch() == epoch);
    assert(r.status()["finger_faults"] == Json::array({36}));
    assert(!headset(r, "CMD_START"));
    // Loss of feedback revokes the hold. Fresh feedback alone cannot restart it.
    r.reading.hand_stamp[1] = r.t - .2;
    r.c.hand_feedback(std::nullopt, r.t);
    r.c.manual_watchdog(r.t, r.device, &r.reading);
    r.tick();
    assert(!r.last.hands && !r.c.following() && r.status()["finger_faults"] == Json::array({36}));

    ManualRig isolated("upper");
    follow(isolated);
    isolated.reading.finger_data[1]->reserve[1][1] = 1;
    isolated.tick();
    assert(!isolated.last.hands && !isolated.c.following() && isolated.status()["finger_faults"] == Json::array({36}));
}
void start_interlocks() {
    for (auto action : {"manual_target", "manual_joint", "manual_move", "manual_jog", "manual_deepseek"}) {
        ManualRig r("mobile");
        r.c.allow_deepseek(true);
        camera(r);
        assert(!r.c.status(r.t)["can_vision"] && r.c.status(r.t)["vision_can_takeover"]);
        Arm q{};
        q[0] = .10;
        const std::string verb(action);
        Json fields = instruction;
        if (verb == "manual_target")
            fields = {{"seq", 1}, {"q", q}};
        else if (verb == "manual_joint")
            fields = {{"joint", 15}, {"angle_deg", 5}};
        else if (verb == "manual_move")
            fields = {{"distance_m", .1}, {"yaw_deg", 0}};
        else if (verb == "manual_jog")
            fields = {{"jog_id", r.fields()["sample"]}, {"forward",1}, {"left",0}, {"turn",0}};
        assert(r.request(verb, fields).first == 200);
        r.tick();
        camera(r);
        assert(!r.c.status(r.t)["can_vision"] && !headset(r, "CMD_START") && !r.c.following());
        assert(!r.c.status(r.t)["vision_can_takeover"] && !headset(r, "CMD_MOBILE"));
        assert(r.request("manual_mode", {{"mode","upper"}}).first == 409);
    }
}
void isolated_arm_follow() {
    for (const bool mobile : {false, true}) {
        ManualRig r(mobile ? "mobile" : "upper");
        const auto hb = [&] {
            return vision_state(r.c.status(r.t), Json{{"ready",true},{"activation_claimed",true}}).at("hb");
        };
        camera(r);
        assert(!headset(r, "CMD_START_ARMS")); // No isolation, no degraded tracking.
        auto &stop = r.reading.finger_data[1]->reserve[1][1];
        stop = 1;
        r.tick();
        r.tick();
        camera(r);
        const auto prior = hb();
        assert(prior["FINGER_FAULT_MASK"] == 128 && prior["VISION_CAN_TAKEOVER"] && !prior["INITIALIZING"]);
        assert(!prior["CAN_VISION"] && !prior["VISION_ARMS_ONLY"] && prior["VISION_START_ISSUE"].is_string());
        assert(!headset(r, "CMD_START")); // Tracking cannot silently inherit another lease.
        assert(headset(r, mobile ? "CMD_MOBILE" : "CMD_UPPER"));
        r.tick();
        camera(r);
        const auto current = hb();
        assert(current["VISION_OWNS_MODE"] && current["CAN_VISION"] && current["VISION_ARMS_ONLY"]);
        assert(current["VISION_START_ISSUE"].is_null() && current["VISION_START_CODE"].is_null());
        assert(prior["VISION_START_CODE"] == "arms_only_takeover" && !prior["VISION_TARGET_FRESH"]);
        assert(!headset(r, "CMD_START")); // No implicit consent.
        assert(headset(r, "CMD_START_ARMS"));
        const auto waist = r.last.waist;
        for (int i = 0; i < 7; ++i) {
            r.tick();
            camera(r);
            solve(r, .7);
            assert(!r.last.hands && r.last.waist == waist && r.last.finger_stops == 128);
        }
        assert(r.c.following() && r.last.q[0] > 0 && !headset(r, "CMD_HEAD_ON"));
        assert(hb()["VISION_TARGET_FRESH"]);
        assert(!r.gait.moves && !r.gait.jogs);
        stop = 0; // Still fresh, but the bridge lost its isolation state.
        r.tick();
        assert(!r.c.following() && !r.last.hands && !hb()["CAN_VISION"]);
        r.tick();
        camera(r);
        std::string issue;
        assert(!r.c.headset_command("CMD_START_ARMS", r.c.epoch(), r.fields()["sample"], r.t,
                                    r.device, &r.reading, &issue) && issue == "finger_stop_unconfirmed");
        stop = 1;
        r.tick();
        assert(!r.c.following());
        camera(r);
        assert(headset(r, "CMD_START_ARMS"));
        r.reading.finger_data[0]->reserve[2][1] = 1;
        r.tick();
        assert(!r.c.following() && !r.last.hands && hb()["FINGER_FAULT_MASK"] == 132);
        r.tick();
        camera(r);
        assert(headset(r, "CMD_START_ARMS"));
        r.reading.finger_data[1]->reserve[1][0] = 0;
        r.tick();
        assert(!r.c.following() && !r.last.hands && !hb()["CAN_VISION"]);
        r.reading.finger_data[1]->reserve[1][0] = 0x47314631u;
        r.tick();
        camera(r);
        assert(headset(r, "CMD_START_ARMS"));
        assert(r.request("manual_estop").first == 200);
        assert(!r.c.following() && r.status()["locked"] && !hb()["CAN_VISION"]);
    }
}
void selection() {
    ManualRig r("upper");
    assert(r.request("manual_stop").first == 200);
    for (int i = 0; i < 160; ++i)
        r.tick();
    assert(r.status()["mode"] == "off");
    camera(r, 0, false);
    assert(!headset(r, "CMD_OFF"));
    assert(headset(r, "CMD_MOBILE"));
    auto stale = tracking_fixture::camera();
    r.tick();
    assert(!r.c.headset_frame(stale, r.t, r.t));
    stale["manual_runtime"] = r.fields()["runtime_id"];
    stale["manual_epoch"] = r.c.epoch() - 1;
    assert(!r.c.headset_frame(stale, r.t, r.t));
    for (int i = 0; i < 40; ++i) {
        r.tick();
        camera(r, 0, false);
    }
    assert(r.c.status(r.t)["vision_owns_mode"] && r.status()["ready"] && r.status()["waist_hold"]);
    assert(r.request("manual_keepalive", {{"client", std::string(32, '0')}}).first == 409);
    assert(headset(r, "CMD_UPPER"));
    r.tick();
    assert(r.status()["mode"] == "upper" && !r.status()["waist_hold"]);
}
void mode_transfer() {
    const Json claim{{"mode","upper"}, {"direct",true}, {"takeover",true}};
    ManualRig r("upper");
    const auto old = r.fields();
    const auto advertised = [&] {
        return vision_state(r.c.status(r.t, &r.reading), Json{{"ready",true}}).at("hb").at("VISION_CAN_TAKEOVER").get<bool>();
    };
    assert(advertised() && !r.c.status(r.t)["mac_online"] && r.status()["mode_control_v2"]);
    auto old_frame = tracking_fixture::camera();
    old_frame["manual_runtime"] = old["runtime_id"];
    old_frame["manual_epoch"] = r.c.epoch() - 1;
    assert(!r.c.headset_frame(old_frame, r.t, r.t) && advertised());
    assert(r.request("manual_mode", claim).first == 409); // not another API lease
    assert(!headset(r, "CMD_MOBILE")); // no current head observation
    camera(r, 0, false);
    r.reading.body.q[0] = .079; // A newer watchdog observation preempts an older good frame.
    std::string reason;
    assert(!advertised() && !r.c.headset_command("CMD_MOBILE", r.c.epoch(), old.at("sample"), r.t,
                                                 r.device, &r.reading, &reason));
    assert(reason == "hold_unsettled" && r.c.epoch() == old.at("epoch"));
    r.reading.body.q[0] = 0;
    assert(advertised());
    assert(headset(r, "CMD_MOBILE"));
    assert(!advertised() && r.status()["vision_owns_mode"] && r.status()["mode"] == "mobile");
    assert(r.request("manual_keepalive", old).second["error"] == "stale_epoch");
    assert(r.request("manual_mode", claim).first == 409); // no stable interval yet
    for (int i = 0; i < 20; ++i) {
        r.tick();
        camera(r, 0, false);
    }
    const auto e = r.c.epoch();
    assert(r.status()["can_takeover_vision"]);
    assert(r.request("manual_stop").second["error"] == "manual_owned");
    assert(r.request("manual_retake", {{"mode","mobile"}}).second["error"] == "manual_owned");
    assert(r.c.epoch() == e);
    r.reading.body.q[0] = .079;
    assert(!r.status()["can_takeover_vision"] && r.request("manual_mode", claim).first == 409);
    r.reading.body.q[0] = 0;
    auto stale = claim;
    stale["sample"] = r.fields()["sample"];
    assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
    assert(!r.status()["can_takeover_vision"]);
    r.tick();
    assert(r.status()["can_takeover_vision"]);
    assert(r.request("manual_mode", stale).second["error"] == "stale_sample");
    assert(r.request("manual_mode", {{"mode","upper"}, {"direct",true}}).first == 409);
    assert(r.request("manual_mode", {{"mode","full"}, {"direct",true}, {"takeover",true}}).first == 409);
    assert(r.request("manual_mode", claim).first == 200);
    assert(!r.status()["vision_owns_mode"] && r.c.epoch() != e);
    assert(!r.c.headset_command("CMD_MOBILE", e, r.fields()["sample"], r.t, r.device, &r.reading));
    assert(r.gait.moves == 0 && r.gait.jogs == 0);
    ManualRig busy("mobile");
    busy.gait.state.moving = true;
    camera(busy);
    assert(!headset(busy, "CMD_UPPER"));
    busy.gait.state.moving = false;
    busy.gait.state.still = false;
    assert(!headset(busy, "CMD_UPPER"));
    assert(busy.request("manual_mode", {{"mode","upper"}}).second["error"] == "not_stationary");
    busy.gait.state.still = true;
    assert(busy.request("manual_vla", {{"enabled",true}}).first == 200);
    assert(!headset(busy, "CMD_UPPER"));
    ManualRig lower("full");
    for (int i = 0; i < 18; ++i)
        lower.tick();
    assert(lower.c.status(lower.t)["vision_can_takeover"]);
    assert(lower.request("manual_joint", {{"joint",3},{"angle_deg",25.}}).first == 200);
    lower.tick();
    camera(lower);
    assert(!lower.c.status(lower.t)["vision_can_takeover"] && !headset(lower, "CMD_FULL"));
    assert(lower.request("manual_mode", {{"mode","upper"}}).second["error"] == "controller_busy");
}

void cancel_pending() {
    const Json cancel{{"mode", "off"}, {"cancel_pending", true}};
    for (bool late : {false, true}) {
        ManualRig r("upper", true);
        auto &g = r.gait.state;
        g.odometry = g.still = r.gait.allow_transition = true;
        assert(r.request("manual_mode", {{"mode","sport"}, {"cancel_pending",true}}).first == 400);
        assert(r.request("manual_mode", {{"mode","sport"}, {"direct",true},
                                         {"supported",true}, {"grounded",true}}).first == 200);
        r.tick();
        assert(r.status()["pending_mode"] == "sport");
        camera(r, 0, false);
        assert(!headset(r, "CMD_CANCEL_MODE"));
        auto wrong_owner = cancel;
        wrong_owner["client"] = std::string(32, 'd');
        assert(r.request("manual_mode", wrong_owner).second["error"] == "manual_owned");
        if (!late) {
            assert(r.request("manual_mode", cancel).first == 200);
            assert(!r.gait.transitions && !r.device.disarms && r.status()["authority"] == "vision");
            continue;
        }
        auto delayed = r.fields();
        delayed.update(cancel);
        assert(r.request("manual_keepalive").first == 200);
        r.tick();
        assert(r.gait.transitions == 1 && r.device.disarms == 1);
        g.low = g.switching = false;
        g.fsm = 501;
        g.ai = g.ready = g.handoff_done = g.sdk_authority = true;
        r.tick();
        assert(r.status()["ready"] && r.status()["mode"] == "sport");
        assert(r.request("manual_mode", delayed).second["error"] == "stale_epoch");
        assert(r.status()["ready"] && r.status()["epoch"] == delayed["epoch"]);
    }
    for (bool completed : {false, true}) {
        ManualRig r("full");
        auto &g = r.gait.state;
        g.odometry = g.still = r.gait.allow_transition = true;
        for (int i = 0; i < 18; ++i)
            r.tick();
        camera(r, 0, false);
        assert(headset(r, "CMD_SPORT"));
        r.tick();
        camera(r, 0, false);
        assert(!headset(r, "CMD_OFF")); // Only a pending-specific cancellation is valid here.
        r.tick();
        assert(g.switching && r.gait.transitions == 1 && r.device.disarms == 1);
        camera(r, 0, false);
        const auto epoch = r.c.epoch();
        const auto sample = r.fields()["sample"].get<Id>();
        if (completed) {
            g.low = g.switching = false;
            g.ai = g.ready = g.handoff_done = g.sdk_authority = true;
            g.fsm = 501;
            r.tick();
            camera(r, 0, false);
            std::string reason;
            assert(!r.c.headset_command("CMD_CANCEL_MODE", epoch, sample, r.t, r.device, &r.reading, &reason));
            assert(reason == "stale_epoch" && r.c.epoch() == epoch && r.status()["mode"] == "sport");
            continue;
        }
        const auto stops = r.gait.stops;
        assert(headset(r, "CMD_CANCEL_MODE") && r.gait.stops > stops);
        const auto state = r.c.status(r.t);
        assert(state["mode"] == "vision" && state["reason"] == "manual_exit" && state["mode_switching"] &&
               state["epoch"] != epoch && !state["vision_owns_mode"]);
        assert(!r.c.headset_command("CMD_CANCEL_MODE", epoch, sample, r.t, r.device, &r.reading));
        // A vendor RPC that was already in flight must not rearm the cancelled lease.
        g.low = g.switching = false;
        g.ai = g.ready = g.handoff_done = g.sdk_authority = true;
        g.fsm = 501;
        r.tick();
        assert(!r.status()["switching"] && r.status()["mode"] == "off" && !r.c.following());
    }
}

// Recreate a deliberate pause with the left shoulder 0.079 rad below its
// last command. Simulate sensor feedback independently of the emitted goal.
void paused(ManualRig &r) {
    r.gait.state.odometry = r.gait.state.still = r.gait.allow_transition = true;
    assert(r.request("manual_stop").first == 200);
    r.tick();
    camera(r);
    assert(r.c.command("CMD_START", r.c.epoch(), r.fields()["sample"], r.t));
    r.tick();
    assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
    r.tick();
    r.reading.body.q[0] = (*r.reading.body.joints)[15] = .079;
    r.tick();
    r.reading.body.q[0] = (*r.reading.body.joints)[15] = .079;
    assert(!r.c.status(r.t)["hold_confirmed"] && r.status()["standby_ready"]);
}

void settle_then_switch() {
    const Json mobile{{"mode","mobile"}, {"direct",true}, {"supported",true}, {"grounded",true}};
    for (const bool headset_request : {false, true}) {
        ManualRig r("upper", true);
        paused(r);
        if (headset_request) {
            camera(r, 0, false);
            assert(headset(r, "CMD_MOBILE"));
        } else {
            auto unconfirmed = mobile;
            unconfirmed.erase("grounded");
            assert(r.request("manual_mode", unconfirmed).second["error"] == "ground_required");
            assert(r.request("manual_mode", mobile).first == 200);
        }
        const auto e = r.c.epoch();
        r.tick();
        assert(!r.device.disarms && r.last.gravity_scale == 0 && r.last.q[0] == 0);
        assert(r.status()["pending_mode"] == "mobile" && r.status()["vision_owns_mode"] == headset_request);
        for (int i = 0; i < 100 && !r.device.disarms; ++i) {
            if (headset_request)
                camera(r, 0, false);
            else
                assert(r.request("manual_keepalive").first == 200);
            if (i < 75)
                r.reading.body.q[0] = (*r.reading.body.joints)[15] = .079;
            r.tick();
            assert(r.last.q[0] == 0 && !r.last.hands);
            if (i < 75)
                assert(!r.device.disarms && r.status()["gait_reason"] == "hold_settling");
        }
        assert(r.device.disarms == 1 && r.gait.transitions == 1);
        r.gait.state.low = r.gait.state.switching = false;
        r.gait.state.fsm = 501;
        r.gait.state.handoff_done = r.gait.state.ai = r.gait.state.ready = r.gait.state.sdk_authority = true;
        r.tick();
        assert(r.c.epoch() == e && r.status()["mode"] == "mobile" && !r.status()["switching"]);
        assert(!r.gait.moves && !r.gait.jogs && !r.c.following());
    }
    enum Trial { recover, timeout, disconnect, emergency, excess };
    for (auto scenario : {recover, timeout, disconnect, emergency, excess}) {
        ManualRig r("upper", true);
        paused(r);
        if (scenario == excess) {
            r.reading.body.q[0] = (*r.reading.body.joints)[15] = .12;
            assert(r.request("manual_mode", mobile).second["error"] == "hold_unsettled");
            continue;
        }
        assert(r.request("manual_mode", {{"mode","upper"},{"direct",true}}).first == 200);
        r.tick();
        if (scenario == emergency)
            assert(r.request("manual_estop").first == 200);
        for (int i = 0; i < 150 && r.status()["switching"]; ++i) {
            if (scenario != disconnect)
                assert(r.request("manual_keepalive").first == 200);
            if (scenario == timeout || scenario == disconnect)
                r.reading.body.q[0] = (*r.reading.body.joints)[15] = .079;
            r.tick();
        }
        assert(!r.device.disarms && !r.gait.transitions && !r.status()["switching"]);
        if (scenario == recover)
            assert(r.status()["mode"] == "upper" && r.status()["ready"]);
        if (scenario == timeout)
            assert(r.status()["reason"] == "hold_unsettled");
        if (scenario == disconnect)
            assert(r.status()["reason"] == "transition_lease_lost" && r.last.gravity_scale == 0);
        if (scenario == emergency)
            assert(r.status()["locked"]);
        if (scenario == timeout || scenario == disconnect) {
            assert(!r.c.status(r.t)["hold_confirmed"]);
            const auto epoch = r.c.epoch();
            assert(r.request("manual_mode", mobile).first == 200);
            assert(r.c.epoch() != epoch && r.status()["pending_mode"] == "mobile");
            assert(!r.device.disarms && !r.gait.transitions);
        }
    }
    // A watchdog sample can be newer than the last complete control frame.
    for (bool before_request : {true, false}) {
        ManualRig r("upper", true);
        paused(r);
        r.reading.body.q[0] = (*r.reading.body.joints)[15] = .05;
        r.tick();
        assert(r.c.status(r.t)["hold_confirmed"]);
        if (before_request)
            r.reading.body.q[0] = (*r.reading.body.joints)[15] = .079;
        assert(r.request("manual_mode", mobile).first == 200);
        r.tick();
        assert(r.request("manual_keepalive").first == 200);
        r.reading.body.q[0] = (*r.reading.body.joints)[15] = .079;
        r.tick();
        assert(!r.device.disarms && !r.gait.transitions);
        assert(r.status()["gait_reason"] == "hold_settling");
    }
}
// Keep an existing low-level manual writer, distinct from a paused vision hold.
// The rig echoes each write, so inject the measured sag again before every tick.
void manual_hold_handoff() {
    const Json mobile{{"mode","mobile"}, {"direct",true}, {"supported",true}, {"grounded",true}};
    const auto prepare = [](ManualRig &r, bool headset_owner) {
        r.gait.state.odometry = r.gait.state.still = r.gait.allow_transition = true;
        assert(r.request("manual_joint", {{"joint",15}, {"angle_deg",1.}}).first == 200);
        for (int i = 0; i < 8; ++i)
            r.tick();
        if (headset_owner) {
            assert(r.request("manual_stop").first == 200);
            r.tick();
            camera(r, 0, false);
            assert(headset(r, "CMD_UPPER"));
            r.tick();
        }
        assert(r.status()["ready"] && r.status()["vision_owns_mode"] == headset_owner);
        assert(r.last.q[0] > 0 && !r.last.arm_sdk && r.last.gravity_scale < 1.);
    };
    const auto shoulder = [](ManualRig &r, double q) {
        r.reading.body.q[0] = (*r.reading.body.joints)[15] = q;
    };
    enum Trial { head_first, tick_first, drift, timeout, mac_upper, mac_full };
    for (auto trial : {head_first, tick_first, drift, timeout, mac_upper, mac_full}) {
        const bool vision = trial != mac_upper && trial != mac_full;
        ManualRig r(trial == mac_full ? "full" : "upper", true);
        prepare(r, vision);
        const auto goal = r.last.q;
        const double sag = goal[0] + .079;
        if (trial != drift) {
            shoulder(r, sag);
            r.tick();
            shoulder(r, sag);
        }
        const auto start = r.t;
        const auto target = trial == mac_full ? "sport" : "mobile";
        if (vision) {
            camera(r, 0, false);
            assert(headset(r, "CMD_MOBILE"));
        } else {
            auto request = mobile;
            request["mode"] = target;
            assert(r.request("manual_mode", request).first == 200);
        }
        assert(r.status()["pending_mode"] == target);
        if (trial == tick_first || !vision) {
            r.tick();
            assert(!r.device.disarms && r.last.q == goal);
        } else {
            r.t += .004; // A new-epoch camera packet arrives before the first writer tick.
        }
        double stable = 0;
        for (int i = 0; i < 150 && !r.device.disarms; ++i) {
            if (vision)
                camera(r, 0, false);
            else
                assert(r.request("manual_keepalive").first == 200);
            const bool recovered = trial != timeout && i >= (trial == tick_first ? 80 : 8);
            shoulder(r, recovered ? goal[0] : sag);
            const bool supported = r.last.gravity_scale == 1.;
            r.tick();
            if (trial == timeout && !r.status()["switching"])
                break;
            assert(r.last.q == goal && !r.last.arm_sdk && !r.last.hands);
            if (recovered && supported && !stable)
                stable = r.t;
            if (!stable || r.t - stable < .15 - 1.e-8)
                assert(!r.device.disarms && !r.gait.transitions);
            if (!r.device.disarms)
                assert(r.status()["gait_reason"] == "hold_settling");
        }
        if (trial == timeout) {
            assert(r.t - start >= 4. && r.t - start < 4.04);
            assert(!r.device.disarms && !r.gait.transitions && r.status()["reason"] == "hold_unsettled");
        } else {
            assert(r.device.disarms == 1 && r.gait.transitions == 1);
        }
        assert(!r.gait.moves && !r.gait.jogs);
    }
    for (bool speed : {false, true}) {
        ManualRig r("upper", true);
        prepare(r, true);
        const auto epoch = r.c.epoch();
        shoulder(r, r.last.q[0] + (speed ? .079 : .109));
        if (speed)
            r.reading.body.dq[0] = r.reading.joint_data->dq[15] = .16f;
        camera(r, 0, false);
        assert(!headset(r, "CMD_MOBILE") && r.c.epoch() == epoch);
        assert(!r.device.disarms && !r.gait.transitions);
    }
    // A different owner must never inherit the existing writer's settling exception.
    ManualRig r("upper", true);
    prepare(r, false);
    assert(r.request("manual_keepalive").first == 200);
    for (int i = 0; i < 18; ++i)
        r.tick();
    assert(r.c.status(r.t)["vision_can_takeover"]);
    const auto epoch = r.c.epoch();
    shoulder(r, r.last.q[0] + .079);
    camera(r, 0, false);
    assert(!headset(r, "CMD_MOBILE") && r.c.epoch() == epoch);
    assert(!r.device.disarms && !r.gait.transitions);
}
void sport() {
    ManualRig r("sport");
    assert(r.status()["ready"] && !r.status()["waist_hold"] && r.last.source.empty());
    for (const auto &joint : r.status().at("joints").get<Json::array_t>())
        assert(!joint["writable"]);
    camera(r);
    assert(!headset(r, "CMD_START"));
    assert(r.request("manual_joint", {{"joint",15},{"angle_deg",0}}).first != 200);
    assert(r.request("manual_vla", {{"enabled",true}}).first != 200);
    assert(r.request("manual_move", {{"distance_m",.2},{"yaw_deg",10}}).first == 200);
    r.tick();
    assert(r.request("manual_hold").first == 200);
    r.tick();
    assert(r.request("manual_jog", {{"jog_id", r.fields()["sample"]}, {"forward",1},{"left",0},{"turn",1}}).first == 200);
    r.tick();
    assert(r.gait.renewals > 0 && r.gait.forward == 1 && r.gait.turn == 1 && r.last.source.empty());
    assert(r.request("manual_estop").first == 200 && !r.gait.state.moving);
    ManualRig mobile("mobile");
    assert(mobile.request("manual_mode", {{"mode","sport"}}).first == 200);
    assert(!mobile.status()["ready"]);
    for (int i = 0; i < 40; ++i) {
        mobile.tick();
        if (i % 10 == 5)
            assert(mobile.request("manual_keepalive").first == 200);
    }
    assert(mobile.status()["ready"] && !mobile.status()["waist_hold"] && mobile.last.arm_weight == 0);
    // Sport is a real release. On a later claim, exit to the new vendor
    // posture instead of an obsolete arm position saved before sport.
    mobile.reading.body.q[0] = (*mobile.reading.body.joints)[15] = .05;
    mobile.tick();
    camera(mobile);
    assert(headset(mobile, "CMD_MOBILE"));
    for (int i = 0; i < 40; ++i) {
        mobile.tick();
        camera(mobile);
    }
    assert(mobile.status()["ready"] && headset(mobile, "CMD_OFF"));
    for (int i = 0; i < 135; ++i) {
        mobile.tick();
        assert(std::abs(mobile.last.q[0] - .05) < 1.e-6);
    }
    assert(mobile.status()["mode"] == "off");
}
void deepseek() {
    for (auto mode : {"upper", "full"}) {
        ManualRig r(mode);
        r.c.allow_deepseek(true);
        assert(r.request("manual_deepseek", instruction).first != 200);
    }
    for (auto mode : {"mobile", "sport"}) {
        ManualRig r(mode);
        assert(r.request("manual_deepseek", instruction).first != 200);
        r.c.allow_deepseek(true);
        for (auto key : {"max_travel_m", "speed_m_s", "turn_deg_s"}) {
            Json invalid = instruction;
            invalid[key] = 9999;
            assert(r.request("manual_deepseek", invalid).first != 200);
        }
        const Id e = r.c.epoch();
        assert(r.request("manual_hold").first == 200);
        assert(r.request("manual_deepseek", instruction).first == 409);
        r.tick();
        Id s = r.fields()["sample"];
        assert(r.request("manual_deepseek", instruction).first == 200);
        assert(r.status()["deepseek_pending"]);
        r.c.finish_deepseek(e, s, {Kind::move, .16, .16, 0}, r.t, &r.reading);
        assert(r.status()["deepseek_state"] == "rejected" && r.gait.moves == 0);
        r.tick();
        s = r.fields()["sample"];
        assert(r.request("manual_deepseek", instruction).first == 200);
        r.tick();
        assert(r.request("manual_hold").first == 200);
        r.c.finish_deepseek(e, s, {Kind::move, .1, 0, 5}, r.t, &r.reading);
        assert(!r.gait.moves && r.status()["deepseek_state"] == "cancelled");
        r.tick();
        s = r.fields()["sample"];
        assert(r.request("manual_deepseek", instruction).first == 200);
        r.c.finish_deepseek(e, s, {Kind::move, .1, 0, 5}, r.t, &r.reading);
        assert(r.gait.moves == 1 && r.gait.budget == .2 && r.gait.speed == .12 && r.gait.turn_speed == 9);
        r.gait.stop();
        r.gait.state.reason = "travel_limit";
        r.gait.state.travel_m = .2;
        r.tick();
        assert(r.status()["deepseek_state"] == "travel_limit" && r.status()["travel_m"] == .2);
        r.c.finish_deepseek(e, s, {Kind::move, .1, 0, 5}, r.t, &r.reading);
        assert(r.gait.moves == 1);
        s = r.fields()["sample"];
        assert(r.request("manual_deepseek", instruction).first == 200);
        assert(r.request("manual_estop").first == 200);
        r.c.finish_deepseek(e, s, {Kind::move, .1, 0, 5}, r.t, &r.reading);
        assert(r.gait.moves == 1 && !r.gait.state.moving && r.status()["locked"]);
    }
}
} // namespace
#endif
int main() {
#ifndef G1_WITH_DDS
    targets();
    selection();
    mode_transfer();
    cancel_pending();
    settle_then_switch();
    manual_hold_handoff();
    tracking();
    headset_finger_fault();
    start_interlocks();
    isolated_arm_follow();
    sport();
    deepseek();
#endif
}
