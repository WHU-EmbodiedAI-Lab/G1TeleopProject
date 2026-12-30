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
           !hb["INITIALIZING"] && !hb["VISION_OWNS_MODE"]);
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
        auto e = r.c.epoch();
        assert(!headset(r, "CMD_START"));
        follow(r);
        // A delayed preset request must never pause or take over a manual session.
        const auto hb = vision_state(r.c.status(r.t), Json{{"ready", true}}).at("hb");
        for (const auto *verb : {"CMD_PAUSE_HOME", "CMD_PAUSE_MODEL", "CMD_PAUSE_SIDES"}) {
            assert(!hb.at(std::string("CAN_") + (verb + 4)).get<bool>());
            assert(!r.c.command(verb, e, r.fields()["sample"], r.t));
            assert(r.c.following() && r.c.epoch() == e);
        }
        assert(!headset(r, "CMD_MOBILE") && !headset(r, "CMD_UPPER"));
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
    walk(f);
    for (int i = 0; i < 32; ++i) {
        f.tick();
        if (!f.status()["ready"].get<bool>())
            break;
        camera(f);
    }
    assert(!f.status()["ready"]); // A camera never renews someone else's lease.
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
void selection() {
    ManualRig r("upper");
    assert(r.request("manual_stop").first == 200);
    for (int i = 0; i < 160; ++i)
        r.tick();
    assert(r.status()["mode"] == "off");
    camera(r, 0, false);
    assert(!headset(r, "CMD_FULL") && !headset(r, "CMD_SPORT"));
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
    tracking();
    headset_finger_fault();
    sport();
    deepseek();
#endif
}
