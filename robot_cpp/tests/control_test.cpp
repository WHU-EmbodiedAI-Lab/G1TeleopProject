#include "g1/control.hpp"
#include "manual_fixture.hpp"
#include <cassert>
#include <iostream>
using namespace g1;
namespace {
constexpr double eps = 1e-9;
const std::string id(32, 'c');
struct Rig {
    double t = 100;
    Control c;
    Output last{};
    int writes = 0;
    Frame f;
    Rig(bool independent = false, bool stop_only = false, Arm initial = {})
        : c(false, t, 41, 71, independent, stop_only) {
        f.q = initial;
        f.battery = 36.;
        f.rpy = std::array<double, 3>{};
        f.joints = std::array<double, 29>{};
        for (int i = 0; i < 8; i++)
            tick();
    }
    Json state() { return c.status(t); }
    Reply api(std::string a, Json b = Json::object()) {
        if (a != "stop" && a != "status") {
            if (a != "heartbeat")
                b["epoch"] = c.epoch();
            b["supervisor"] = id;
        }
        return c.handle("mac", a, b, t);
    }
    void tick(double dt = .03, bool pulse = false) {
        t += dt;
        if (pulse)
            c.pulse(t, true, t);
        f.stamp = t;
        assert(c.step(f, t, [this](Output &o) {
            writes++;
            last = o;
            return true;
        }));
    }
    void supervise() { assert(api("supervise").first == 200); }
    void mode(std::string m) { assert(api("mode", {{"mode", m}}).first == 200); }
    void follow() {
        if (state()["mac_stop_only"] == false) {
            supervise();
            mode("vision");
        }
        tick(.03, true);
        assert(c.command("CMD_START", c.epoch(), state()["sample"], t));
        assert(c.leave_standby(c.epoch(), t));
        assert(c.activate(c.epoch(), t, [] { return true; }));
        tick(.03, true);
        assert(last.source == "hold" && state()["home_available"] == true);
    }
    void vision(double v) {
        t += .001;
        c.pulse(t, true, t);
        Output o;
        o.q[0] = v;
        o.gravity_scale = .5;
        assert(c.vision(c.epoch(), o, t, t));
        tick(.029, true);
    }
    Json target(double v = 0) {
        Arm q{};
        q[0] = v;
        return {{"epoch", c.epoch()}, {"sample", state()["sample"]}, {"seq", 1}, {"q", q}};
    }
    void activate_api() {
        assert(c.request_activation(t) && c.activate(c.epoch(), t, [] { return true; }));
        tick();
        assert(state()["hold_confirmed"] == true);
    }
    Json plan_ids(int seq = 1) {
        return {{"epoch", c.epoch()}, {"sample", state()["sample"]}, {"seq", seq}};
    }
    Json preset_request(const char *name) {
        return {{"epoch", c.epoch()}, {"sample", state()["sample"]}, {"preset", name}};
    }
};
void driver_limits() {
    Arm measured{}, target{}, effort{};
    measured[0] = 2.9;
    target[0] = 2.65;
    // Without the measured-position check this pair produced 2.78 rad after clipping.
    assert(!bounded_arm_command(measured, target, effort));
    measured[0] = 2.60;
    auto unchanged = bounded_arm_command(measured, target, effort);
    assert(unchanged && (*unchanged)[0] == float(target[0]));
    target[0] = 2.2;
    target[7] = .2;
    auto clipped = bounded_arm_command(measured, target, effort);
    assert(clipped && valid_arm(*clipped));
    assert(std::abs((*clipped)[0] - 2.48) < 1.e-6 && std::abs((*clipped)[7] - .06) < 1.e-6);
    effort[12] = 5.01;
    assert(!bounded_arm_command(measured, target, effort));
    effort[12] = NAN;
    assert(!bounded_arm_command(measured, target, effort));
    effort[12] = 0;
    measured[0] = NAN;
    assert(!bounded_arm_command(measured, target, effort));
    measured[0] = 0;
    target[0] = 3;
    assert(!bounded_arm_command(measured, target, effort));
    for (double invalid : {NAN, INFINITY, -INFINITY}) {
        Arm bad{};
        bad[13] = invalid;
        assert(!bounded_arm_command(bad, {}, {}));
        assert(!bounded_arm_command({}, bad, {}));
        assert(!bounded_arm_command({}, {}, bad));
    }
}
void driver_endpoints() {
    // Independent G1_29 URDF limits, including the asymmetric shoulder roll joints.
    constexpr Arm lower = {-3.0892, -1.5882, -2.618, -1.0472, -1.972222054, -1.614429558, -1.614429558,
                           -3.0892, -2.2515, -2.618, -1.0472, -1.972222054, -1.614429558, -1.614429558};
    constexpr Arm upper = {2.6704, 2.2515, 2.618, 2.0944, 1.972222054, 1.614429558, 1.614429558,
                           2.6704, 1.5882, 2.618, 2.0944, 1.972222054, 1.614429558, 1.614429558};
    for (size_t i = 0; i < lower.size(); ++i) {
        for (double end : {lower[i], upper[i]}) {
            const float outward = end > 0 ? INFINITY : -INFINITY;
            Arm measured{}, target{};
            measured[i] = end - std::copysign(.06, end);
            target[i] = end;
            auto position = bounded_arm_command(measured, target, {});
            assert(position && valid_arm(*position));
            const float wire = static_cast<float>((*position)[i]);
            assert(wire == (*position)[i] && lower[i] <= wire && wire <= upper[i]);
            // The next outward float must be illegal. Repeated serialization must not drift.
            assert(std::abs(std::nextafter(wire, outward)) > std::abs(end));
            assert(bounded_arm_command(measured, *position, {}) == position);
            target[i] = std::nextafter(end, 0.);
            assert(bounded_arm_command(measured, target, {}) == position);
            target[i] = std::nextafter(end, double(outward));
            assert(!bounded_arm_command(measured, target, {}));
            assert(!bounded_arm_command(target, measured, {}));
        }
    }
}
void vision_wrist_endpoint() {
    constexpr double yaw = 1.614429558;
    Arm initial{};
    initial[2] = -2.605;
    initial[4] = 1.969;
    initial[13] = 1.553958535194397;
    Arm goal = initial;
    goal[2] = -2.618;
    goal[4] = 1.972222054;
    goal[13] = yaw;
    Rig r(true, true, initial);
    r.follow();
    // Exercise the 60-frame startup blend through the real control and wire conversion paths.
    for (int i = 1; i <= 64; ++i) {
        r.f.stamp = r.t += 1. / 30.;
        r.c.pulse(r.t, true, r.t);
        Output target;
        target.gravity_scale = std::min(1., i / 60.);
        target.q = vision_ramp(initial, goal, target.gravity_scale);
        if (i >= 60)
            assert(target.q == goal);
        assert(r.c.vision(r.c.epoch(), target, r.t, r.t));
        assert(r.c.step(r.f, r.t, [&](Output &o) {
            assert(o.source == "vision");
            auto position = bounded_arm_command(r.f.q, o.q, o.effort);
            if (!position)
                return false;
            o.q = *position;
            r.last = o;
            return true;
        }));
    }
    assert(float(yaw) > yaw && r.last.q[13] == std::nextafter(float(yaw), 0.f));
    assert(r.c.following() && r.state()["reason"] == "vision_target" && !r.state()["locked"].get<bool>());

    // The old anchor + (goal - anchor) loses one ULP for this opposite-sign pair.
    Arm from{}, to{};
    from[5] = .5;
    to[5] = -yaw;
    assert(vision_ramp(from, to, 1.) == to);
    assert(vision_ramp(from, to, 0.) == from);
    assert(std::abs(vision_ramp(from, to, .5)[5] - (.5 - yaw) / 2) < eps);

    // Reject a real out-of-range input even if blending would hide it.
    goal[4] = std::nextafter(goal[4], INFINITY);
    Output bad;
    bad.gravity_scale = .5;
    bad.q = vision_ramp(initial, goal, bad.gravity_scale);
    r.t += .001;
    assert(!r.c.vision(r.c.epoch(), bad, r.t, r.t));
    assert(!r.c.following() && r.state()["reason"] == "invalid_ik");
}
void authority() {
    Rig r;
    assert(r.writes == 0);
    r.c.allow_restart();
    assert(!r.state()["can_restart"].get<bool>());
    assert(r.c.handle("api", "mode", {}, r.t).first == 403);
    assert(r.c.handle("mac", "supervise", {{"epoch", 41.0}, {"supervisor", id}}, r.t).second["error"] ==
           "invalid_epoch");
    r.supervise();
    assert(r.api("supervise").second["error"] == "supervision_busy");
    assert(r.c.handle("mac", "heartbeat", {{"supervisor", std::string(32, 'f')}}, r.t).second["error"] ==
           "not_supervisor");
    assert(r.api("mode", {{"mode", "api"}}).second["error"] == "mode_unavailable");
    assert(r.writes == 0);
    auto e = r.c.epoch();
    r.api("stop");
    r.api("stop");
    assert(r.c.epoch() == e + 2);
    assert(r.api("reset").second.at("mode") == "hold");
    assert(r.api("restart").first == 200 && r.c.restarting());
    assert(r.api("reset").second["error"] == "restart_pending");
    r.c.restart_failed(r.t);
    assert(r.state()["can_reset"] == false);
}
void tracking() {
    Rig r;
    r.follow();
    auto e = r.c.epoch();
    r.vision(.5);
    assert(r.last.source == "vision" && std::abs(r.last.q[0] - .03) < eps);
    r.tick();
    assert(r.last.source == "hold" && std::abs(r.last.q[0] - .03) < eps);
    r.c.pulse(r.t, false, r.t, true);
    r.vision(-.5);
    assert(r.last.source == "hold" && r.c.epoch() == e);
    r.vision(-.5);
    assert(r.state()["tracking_recovery"] == true && r.last.q[0] > .029);
    r.c.pulse(r.t, false, r.t);
    assert(!r.c.following() && r.c.epoch() == e + 1 && r.state()["mode"] == "vision");
    assert(!r.c.vision(e, {}, r.t, r.t));
    r.tick(.03, true);
    assert(!r.c.following());
    assert(r.api("restart").first == 409);
    r.api("stop");
    assert(!r.c.permits(r.last, r.t));
}
void moving_vision_hold() {
    // The 30 Hz writer can run twice between successive headset solutions.
    // A moving arm freezes at feedback, not at the last commanded angle.
    for (double support : {.35, 1.}) {
        Rig r(true, true);
        r.follow();
        const auto epoch = r.c.epoch();
        Output target;
        target.q[0] = -.02;
        target.q[7] = -.015;
        target.hands.emplace();
        target.gravity_scale = support;
        assert(r.c.vision(epoch, target, r.t, r.t));
        r.tick(.03, true);
        const auto sent = r.last;
        assert(sent.source == "vision" && sent.hands && sent.gravity_scale == support);

        r.f.q[0] = -.009;
        r.f.q[7] = -.006;
        r.f.dq[3] = .23;
        r.tick(.03, true);
        const auto frozen = r.last;
        assert(frozen.source == "hold" && frozen.q == r.f.q && !frozen.hands);
        assert(frozen.gravity_scale == support && r.c.epoch() == epoch);
        target.q[0] = -.2;
        if (support < 1.) {
            // Longer gaps still require a pair of fresh solutions.
            r.f.q[0] += .002;
            r.tick(.03, true);
            assert(!r.c.permits(sent, r.t));
            assert(r.last.source == "hold" && r.last.q == frozen.q && !r.last.hands);
            assert(r.last.gravity_scale == support);
            assert(r.c.vision(epoch, target, r.t, r.t));
            r.tick(.03, true);
            assert(r.last.source == "hold" && !r.last.hands && r.last.gravity_scale == support);
        }
        assert(r.c.vision(epoch, target, r.t, r.t));
        r.tick(.03, true);
        assert(r.last.source == "vision" && r.last.hands && r.last.gravity_scale == support);
        assert(distance(r.last.q, frozen.q) <= .03 + eps);
        r.tick(.03, true);
        assert(r.last.source == "hold" && r.last.gravity_scale == support);
        assert(r.c.command("CMD_ESTOP", 0, 0, r.t));
        r.tick();
        assert(!r.c.following() && r.c.epoch() != epoch && !r.c.permits(frozen, r.t));
        assert(r.last.gravity_scale == 0 && r.last.effort == Arm{} && !r.last.hands);
    }
}
void frame_deadlines() {
    Rig r(true, true);
    r.follow();
    r.vision(.03);
    const auto start = r.t;
    const auto last = r.last;
    auto epoch = r.c.epoch();
    assert(!r.c.vision(epoch, {}, start - .31, start));
    assert(r.c.epoch() == epoch && r.c.following() && r.c.permits(last, start));
    r.vision(.02);
    assert(r.c.permits(last, r.t));
    // A more recent target must not renew the previous frame.
    assert(!r.c.permits(last, r.t + .02) && r.c.permits(r.last, r.t + .02));
    r.t += .02;
    for (int i = 0; i < 12; ++i) {
        r.tick(.03, true); // fresh headset heartbeat, no usable solve
        assert(r.last.source == "hold" && r.c.following() && r.c.epoch() == epoch);
    }
    assert(r.state()["tracking_hold"] == true);
    r.vision(.4);
    assert(r.last.source == "hold");
    r.vision(.4);
    assert(r.state()["tracking_recovery"] == true);
    assert(r.last.source == "vision" && std::abs(r.last.q[0] - .02) < .002);
    auto previous = r.last;
    r.t += .001;
    r.c.pulse(r.t, true, r.t);
    Output o;
    o.q[0] = -.1;
    assert(r.c.vision(epoch, o, r.t, r.t));
    r.f.stamp = r.t += .029;
    assert(!r.c.step(r.f, r.t, [](Output &) { return Publication::skipped; }));
    assert(r.c.following() && r.c.permits(previous, r.t) && r.state()["locked"] == false);
    assert(r.c.command("CMD_ESTOP", 0, 0, r.t));
    assert(!r.c.permits(previous, r.t) && !r.c.vision(epoch, o, r.t, r.t));
}
void return_home() {
    Rig r;
    r.follow();
    r.vision(.02);
    assert(r.state()["can_pause_home"] == true);
    assert(r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
    assert(r.state()["return_state"] == "settling");
    for (int i = 0; i < 56; i++) {
        if (i % 6 == 0)
            r.api("heartbeat");
        double before = r.last.q[0];
        r.tick(.03, true);
        r.f.q = r.last.q;
        assert(std::abs(r.last.q[0] - before) <= .35 * .03 + eps);
    }
    assert(!r.c.returning() && r.last.q[0] == 0 && r.state()["mode"] == "vision");
    assert(r.state()["return_state"] == "completed");
    Rig u;
    u.follow();
    u.vision(.02);
    u.f.dq[1] = .2;
    assert(u.c.command("CMD_PAUSE_HOME", u.c.epoch(), u.state()["sample"], u.t));
    for (int i = 0; i < 25; i++)
        u.tick(.03, true);
    assert(u.state()["return_state"] == "unsettled" && !u.c.following());
    Rig reject;
    reject.follow();
    reject.vision(.02);
    assert(!reject.c.command("CMD_PAUSE_HOME", reject.c.epoch(), reject.state()["sample"], reject.t, true));
    assert(reject.c.following() && reject.state()["return_state"] == "idle");
    assert(reject.c.permits(reject.last, reject.t));
    assert(u.last.gravity_scale == .5);
    Rig cancel;
    cancel.follow();
    cancel.vision(.02);
    cancel.tick(.02, true);
    assert(cancel.c.command("CMD_PAUSE_HOME", cancel.c.epoch(), cancel.state()["sample"], cancel.t));
    assert(cancel.c.command("CMD_PAUSE", 0, 0, cancel.t));
    assert(cancel.state()["return_state"] == "cancelled");
    Rig other;
    other.follow();
    other.vision(.02);
    assert(other.c.command("CMD_PAUSE_HOME", other.c.epoch(), other.state()["sample"], other.t));
    other.c.pulse(other.t, false, other.t);
    assert(other.state()["locked"] == false && other.state()["return_state"] == "interrupted");
    other.tick();
    assert(other.last.source == "hold" && other.last.gravity_scale == .5);
}
void headset_presets() {
    // Exercise both presets from live tracking and from an established hold,
    // even when no home was captured at boot.
    for (bool model : {false, true}) {
        Rig mac(true, true);
        mac.activate_api();
        Hands fingers{};
        for (auto &hand : fingers)
            hand.fill(.65);
        const auto name = model ? "model" : "sides";
        assert(mac.c.preset(mac.preset_request(name), fingers, mac.t).first == 200);
        for (int i = 0; i < 220 && mac.state()["reason"] != "api_move_done"; ++i) {
            mac.f.q = mac.last.q;
            mac.c.hand_feedback(mac.last.hands.value_or(fingers), mac.t);
            mac.tick();
        }
        assert(mac.state()["reason"] == "api_move_done");
        const auto goal = mac.last.q;
        for (bool paused : {false, true}) {
            Rig r(true, true);
            r.follow();
            r.c.boot_home(std::nullopt);
            r.vision(.02);
            r.f.q = r.last.q;
            if (paused) {
                assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
                r.tick(.03, true);
                r.tick(.03, true);
            } else {
                r.tick(.03, true);
                r.tick(.03, true); // no fresh IK, but confirmed hold and live tracking
            }
            assert(!r.state()["home_available"] && !r.state()["can_pause_home"]);
            assert(!r.state()["can_pause_model"] && r.state()["can_pause_sides"]);
            const auto cmd = model ? "CMD_PAUSE_MODEL" : "CMD_PAUSE_SIDES";
            const Id e = r.c.epoch(), sample = r.state()["sample"];
            assert(!r.c.command("CMD_PAUSE_MODEL", e, sample, r.t));
            r.c.hand_feedback(fingers, r.t);
            assert(r.state()["can_pause_model"]);
            assert(!r.c.command(cmd, e + 1, sample, r.t));
            assert(!r.c.command(cmd, e, sample + 99, r.t));
            assert(!r.c.command(cmd, e, sample, r.t, true));
            assert(r.c.epoch() == e && r.c.following() == !paused);
            assert(r.c.command(cmd, e, sample, r.t));
            assert(!r.c.command(cmd, e, sample, r.t));
            Hands last = fingers;
            bool opened = false;
            for (int i = 1; i <= 280 && r.c.returning(); ++i) {
                const auto before = r.last.q;
                r.f.q = before;
                r.c.hand_feedback(last, r.t);
                r.c.return_head(71, r.c.epoch(), 1000 + i * 30, true, r.t + .029, r.t + .029);
                r.tick();
                assert(distance(before, r.last.q) <= .35 * .03 + eps);
                if (r.last.hands) {
                    assert(model && r.last.source == "return");
                    for (int side = 0; side < 2; ++side)
                        for (int j = 0; j < 6; ++j) {
                            const double d = last[side][j] - (*r.last.hands)[side][j];
                            assert(d >= -eps && d <= .03 + eps);
                        }
                    last = *r.last.hands;
                    opened = last == Hands{};
                }
            }
            assert(r.state()["return_state"] == "completed" && r.last.q == goal && opened == model);
            r.f.q = r.last.q;
            r.tick();
            assert(r.last.source == "hold" && r.last.gravity_scale == 1 && !r.last.hands && !r.c.home());
        }
    }
    for (std::string why : {"hand_lost", "cancelled", "hand_unconfirmed", "stop"}) {
        Rig r(true, true);
        r.follow();
        r.vision(.02);
        Hands fingers{};
        fingers[0][1] = .75;
        r.c.hand_feedback(fingers, r.t);
        assert(r.c.command("CMD_PAUSE_MODEL", r.c.epoch(), r.state()["sample"], r.t));
        for (int i = 0; i < 16; ++i) {
            r.f.q = r.last.q;
            r.c.hand_feedback(fingers, r.t);
            r.tick(.03, true);
        }
        const auto moving = r.last;
        assert(moving.hands && r.c.permits(moving, r.t));
        if (why == "hand_lost")
            r.c.hand_feedback(std::nullopt, r.t);
        else if (why == "hand_unconfirmed") {
            for (int i = 0; r.c.returning() && i < 220; i++) {
                r.f.q = r.last.q;
                r.c.hand_feedback(fingers, r.t);
                r.tick(.03, true);
            }
        } else
            assert(r.c.command(why == "stop" ? "CMD_ESTOP" : "CMD_PAUSE", 0, 0, r.t));
        r.tick();
        assert(!r.c.permits(moving, r.t) && !r.last.hands && !r.c.returning());
        if (why == "stop")
            assert(r.state()["locked"] && r.last.gravity_scale == 0);
        else
            assert(r.state()["return_state"] == why && r.last.gravity_scale >= moving.gravity_scale);
    }
}
void return_with_head_only() {
    Rig cold(true, true);
    cold.c.return_head(71, cold.c.epoch(), 100, true, cold.t, cold.t);
    assert(!cold.state()["vision_online"] && !cold.c.command("CMD_START", cold.c.epoch(), cold.state()["sample"], cold.t));
    for (std::string end : {"finish", "gap", "duplicate", "queued", "stop", "replace", "pause",
                            "invalid", "disconnect", "wrong_identity", "expired"}) {
        Rig r(true, true);
        r.follow();
        r.vision(.03);
        assert(r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
        const Id e = r.c.epoch();
        for (int i = 1; i <= 15; ++i) {
            r.c.return_head(71, e, 50000 + i * 30, true, r.t + .029, r.t + .029);
            r.f.q = r.last.q;
            r.tick();
            assert(r.last.source == "return" && !r.last.hands && !r.c.following());
        }
        assert(r.state()["return_state"] == "moving" && r.state()["return_head_frames"] == 15);
        if (end == "finish") {
            for (int i = 16; i <= 55; ++i) {
                r.c.return_head(71, e, 50000 + i * 30, true, r.t + .029, r.t + .029);
                r.f.q = r.last.q;
                r.tick();
            }
            assert(r.state()["return_state"] == "completed" && r.state()["hold_confirmed"]);
        } else if (end == "stop")
            assert(r.c.command("CMD_ESTOP", 0, 0, r.t));
        else if (end == "replace")
            r.c.replace_tracking(r.t);
        else if (end == "pause")
            assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
        else if (end == "invalid")
            r.c.return_head(71, e, 50480, false, r.t, r.t);
        else if (end == "disconnect")
            r.c.pulse(r.t, false, r.t);
        else {
            for (int i = 1; i <= 9; ++i) {
                const double t = r.t + .029;
                if (end == "duplicate")
                    r.c.return_head(71, e, 50450, true, t, t);
                if (end == "queued")
                    r.c.return_head(71, e, 50450 + i, true, t, t);
                if (end == "wrong_identity") {
                    r.c.return_head(72, e, 50450 + i * 30, true, t, t);
                    r.c.return_head(71, e - 1, 50450 + i * 30, true, t, t);
                }
                if (end == "expired" && i == 9)
                    r.c.return_head(71, e, 50720, true, t, t);
                r.f.q = r.last.q;
                r.tick();
            }
            assert(r.state()["last_return_interruption"] == "tracking_timeout");
        }
        if (end == "stop" || end == "replace")
            assert(r.state()["locked"] && r.state()["reason"] == "vision_stop_emergency");
        else if (end == "pause")
            assert(r.state()["return_state"] == "cancelled");
        else if (end != "finish")
            assert(r.state()["return_state"] == "interrupted");
        r.c.return_head(71, e, 60001, true, r.t + .02, r.t + .02);
        r.tick();
        assert(!r.c.returning() && !r.c.following() && r.last.source == "hold" && !r.last.hands);
        assert(!r.state()["vision_online"] && !r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
    }
}
void interrupted_return() {
    for (const std::string cause : {"tracking_timeout", "invalid_tracking", "disconnected"}) {
        for (bool retry_home : {true, false}) {
            Rig r(true, true);
            r.follow();
            r.vision(.03);
            const auto first = r.c.epoch();
            assert(r.c.command("CMD_PAUSE_HOME", first, r.state()["sample"], r.t));
            for (int i = 0; i < 12; ++i) {
                r.f.q = r.last.q;
                r.tick(.03, true);
            }
            assert(r.state()["return_state"] == "moving");
            if (cause == "tracking_timeout")
                for (int i = 0; i < 8; ++i) {
                    r.f.q = r.last.q;
                    r.tick(.03);
                }
            const auto prior = r.last;
            const Id stale = r.state()["sample"];
            assert(prior.source == "return" && prior.gravity_scale > 0 && r.c.permits(prior, r.t));
            if (cause == "tracking_timeout")
                r.c.expire(r.t += .011);
            else
                r.c.pulse(r.t, false, r.t, cause == "invalid_tracking");
            auto s = r.state();
            assert(s["last_return_interruption"] == cause && s["return_state"] == "interrupted");
            assert(s["mode"] == "vision" && !s["locked"] && !s["vision_online"] && !s["returning"]);
            assert(!r.c.permits(prior, r.t) && !r.c.following() && !r.c.returning());
            assert(!r.c.command("CMD_START", prior.epoch, stale, r.t));
            assert(!r.c.command("CMD_PAUSE_HOME", prior.epoch, stale, r.t));
            auto measured = r.f.q;
            r.f.q[1] += .09337; // stable but outside the measured hold tolerance
            r.tick(.03, true);
            assert(!r.state()["vision_online"]); // first reacquired pair marks a new interval
            r.tick(.03, true);
            assert(r.state()["vision_online"] == true);
            assert(r.last.source == "hold" && r.last.q == measured && !r.last.hands);
            assert(r.last.gravity_scale == prior.gravity_scale && !r.state()["hold_confirmed"]);
            const Id unsettled = r.state()["sample"];
            assert(!r.c.command("CMD_START", r.c.epoch(), unsettled, r.t));
            assert(!r.c.command("CMD_PAUSE_HOME", r.c.epoch(), unsettled, r.t));
            assert(!r.state()["api_available"]);
            r.f.q = measured;
            for (int i = 0; i < 12; ++i) {
                r.tick(.03, true);
                assert(!r.c.returning() && !r.c.following() && r.last.source == "hold");
            }
            assert(r.state()["hold_confirmed"] && r.state()["can_pause_home"]);
            assert(!r.c.command("CMD_START", r.c.epoch(), unsettled, r.t));
            assert(!r.c.vision(first, prior, r.t, r.t));
            assert(r.c.command(retry_home ? "CMD_PAUSE_HOME" : "CMD_START", r.c.epoch(),
                               r.state()["sample"], r.t));
            r.tick(.03, true);
            assert(r.last.gravity_scale == prior.gravity_scale);
            if (retry_home) {
                for (int i = 0; i < 55; ++i) {
                    r.f.q = r.last.q;
                    r.tick(.03, true);
                }
                assert(r.state()["return_state"] == "completed");
            } else {
                r.vision(.04);
                assert(r.last.source == "vision" && r.last.gravity_scale >= prior.gravity_scale);
            }
        }
    }
    for (bool replacement : {false, true}) {
        Rig r(true, true);
        r.follow();
        r.vision(.02);
        assert(r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
        if (replacement)
            r.c.replace_tracking(r.t);
        else
            r.c.fault("writer_failed", r.t);
        r.c.pulse(r.t, false, r.t);
        r.tick(.03, true);
        assert(r.state()["locked"] && !r.c.returning() && r.last.gravity_scale == 0);
        assert(r.state()["reason"] == (replacement ? "vision_stop_emergency" : "writer_failed"));
        assert(!r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
    }
}
void capture_measured_pose() {
    Arm measured{};
    for (size_t i = 0; i < measured.size(); ++i)
        measured[i] = float((i < 7 ? .001 : -.001) * (i + 1));
    Rig r(true, true, measured);
    auto sample = [&] { return r.state()["sample"].get<Id>(); };
    assert(!r.c.capture_pose(r.c.epoch(), sample(), r.t));
    r.follow();
    const Id e = r.c.epoch();
    r.vision(.02);
    assert(!r.c.capture_pose(e, sample(), r.t)); // No settled interval yet.
    for (int i = 0; i < 8; ++i)
        r.vision(.02);
    assert(r.state()["can_set_home"] == true);
    const Id before_motion = sample();
    r.f.dq[13] = .2;
    r.vision(.02);
    assert(!r.c.capture_pose(e, sample(), r.t));
    r.f.dq[13] = 0;
    r.vision(.02);
    assert(r.state()["can_set_home"] == false);
    for (int i = 0; i < 6; ++i)
        r.vision(.02);
    assert(r.state()["can_set_home"] == true);
    assert(!r.c.capture_pose(e, before_motion, r.t)); // Delayed tap spanning motion.
    const Id expired = sample();
    for (int i = 0; i < 25; ++i)
        r.vision(.02);
    assert(!r.c.capture_pose(e, expired, r.t));
    const Id current = sample();
    assert(!r.c.capture_pose(e - 1, current, r.t));
    assert(!r.c.capture_pose(e, current + 1, r.t));
    assert(r.last.q != measured && r.c.capture_pose(e, current, r.t) == measured);
    assert(!r.c.capture_pose(e, current, r.t));
    assert(r.c.following() && !r.c.returning() && r.state()["home_custom"] == false);
    r.tick(.08, true);
    assert(!r.c.capture_pose(e, sample(), r.t)); // Tracking link alive, IK target expired.
}
void custom_return() {
    Arm pose{};
    pose[0] = float(.11);
    pose[6] = float(-.065);
    pose[7] = float(-.14);
    pose[13] = float(.08);
    for (bool paused : {false, true}) {
        Rig r(true, true);
        r.c.boot_home(pose, true);
        r.follow();
        assert(r.state()["home_custom"] == true && r.c.home() == pose);
        Output target;
        target.q[0] = .02;
        target.hands.emplace();
        target.hands->at(1)[3] = .5;
        assert(r.c.vision(r.c.epoch(), target, r.t, r.t));
        r.tick(.03, true);
        assert(r.last.hands);
        if (paused) {
            assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
            r.tick();
            assert(r.state()["hold_confirmed"] == true && r.state()["can_pause_home"] == false);
            assert(!r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
            r.tick(.03, true);
        }
        assert(r.state()["can_pause_home"] == true);
        assert(r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
        assert(!r.c.permits(r.last, r.t) && r.c.returning() && !r.c.following());
        for (int i = 0; i < 64 && r.c.returning(); ++i) {
            const Arm before = r.last.q;
            r.tick(.03, true);
            assert(!r.last.hands && distance(before, r.last.q) <= .35 * .03 + eps);
            r.f.q = r.last.q;
        }
        r.tick(.03, true);
        assert(r.state()["return_state"] == "completed" && r.state()["hold_confirmed"] == true);
        assert(r.last.source == "hold" && !r.last.hands && r.last.q == pose);
    }
}
void headset_emergency() {
    // After a headset stop, a new hand sample can authorize either command.
    // There must be no automatic restart, or requirement to follow before returning.
    for (bool go_home : {false, true}) {
        Rig r(true, true);
        r.follow();
        r.vision(.03);
        r.f.q = r.last.q;
        r.vision(.03); // Deliver the measured pose to the controller before the stop.
        assert(r.c.command("CMD_ESTOP", 0, 0, r.t));
        r.tick();
        assert(r.state()["can_resume"] == true && r.state()["hold_confirmed"] == true);
        assert(r.c.command("CMD_RESUME", r.c.epoch(), r.state()["sample"], r.t));
        r.tick();
        assert(!r.c.following() && !r.c.returning() && !r.last.hands && r.last.source == "hold");
        const std::string command = go_home ? "CMD_PAUSE_HOME" : "CMD_START";
        assert(!r.c.command(command, r.c.epoch(), r.state()["sample"], r.t));
        r.tick(.03, true);
        assert(r.state()["can_pause_home"] == true);
        assert(r.c.command(command, r.c.epoch(), r.state()["sample"], r.t));
        if (!go_home) {
            // The source change publishes one hold before accepting motion.
            r.vision(.025);
            assert(r.c.following() && r.last.source == "hold" && r.last.q == r.f.q && !r.last.hands);
            r.vision(.02);
            assert(r.c.following() && !r.c.returning() && r.last.source == "vision" && r.last.q[0] == .02);
            continue;
        }
        assert(r.c.returning() && !r.c.following());
        for (int i = 0; i < 64 && r.c.returning(); ++i) {
            r.tick(.03, true);
            assert(!r.last.hands);
            r.f.q = r.last.q;
        }
        r.tick(.03, true);
        assert(r.state()["return_state"] == "completed" && r.state()["hold_confirmed"] == true);
        assert(r.last.q == Arm{} && !r.last.hands);
    }
    for (std::string mode : {"vision", "return", "api"}) {
        Rig r(true, true);
        r.follow();
        r.vision(.03);
        if (mode == "return") {
            assert(r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
            for (int i = 0; i < 14; ++i) {
                r.f.q = r.last.q;
                r.tick(.03, true);
            }
            assert(r.state()["return_state"] == "moving");
        } else if (mode == "api") {
            assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
            r.tick();
            assert(r.c.handle("api", "target", r.target(.1), r.t).first == 200);
            r.tick();
            r.tick();
        }
        const auto old = r.last;
        assert(old.source == mode && r.c.permits(old, r.t));
        const Id sample = r.state()["sample"];
        const Arm measured = r.f.q;
        assert(r.c.command("CMD_ESTOP", 0, 0, r.t, true));
        assert(r.state()["locked"] == true && r.state()["reason"] == "vision_stop_emergency");
        assert(!r.c.following() && !r.c.returning() && !r.c.permits(old, r.t));
        assert(!r.c.capture_pose(old.epoch, sample, r.t));
        assert(r.c.handle("api", "target", r.target(), r.t).second["error"] == "locked");
        r.tick(.03, true);
        assert(r.last.source == "hold" && r.last.q == measured && !r.last.hands);
        assert(!r.c.command("CMD_RESUME", old.epoch, sample, r.t));
        assert(!r.c.command("CMD_RESUME", r.c.epoch(), r.state()["sample"], r.t, true));
        assert(r.c.command("CMD_RESUME", r.c.epoch(), r.state()["sample"], r.t));
        assert(!r.c.command("CMD_START", old.epoch, sample, r.t));
        assert(!r.c.command("CMD_PAUSE_HOME", old.epoch, sample, r.t));
        for (int i = 0; i < 10; ++i) {
            r.tick(.03, true);
            assert(!r.c.vision(old.epoch, old, r.t, r.t));
            assert(!r.c.following() && !r.c.returning() && !r.c.permits(old, r.t));
            assert(r.last.source == "hold" && r.last.q == measured && !r.last.hands);
        }
    }
    Rig r(true, true);
    assert(r.c.command("CMD_ESTOP", 0, 0, r.t));
    r.tick();
    assert(r.writes == 0 && r.state()["can_resume"] == true);
    r.c.fault("writer_failed", r.t);
    assert(r.c.command("CMD_ESTOP", 0, 0, r.t));
    r.tick();
    assert(r.state()["reason"] == "writer_failed" && r.state()["can_resume"] == false);
    assert(!r.c.command("CMD_RESUME", r.c.epoch(), r.state()["sample"], r.t));
}
void policy() {
    Rig r;
    r.follow();
    r.mode("hold");
    r.tick();
    r.mode("api");
    Json b = r.target(.1);
    assert(r.c.handle("api", "target", b, r.t).first == 200);
    assert(r.c.handle("api", "target", b, r.t).second["error"] == "replay");
    r.tick();
    assert(r.last.source == "api" && std::abs(r.last.q[0] - .0105) < eps && !r.last.hands);
    for (int i = 0; i < 8; i++) {
        r.f.q = r.last.q;
        r.tick();
    }
    assert(r.state()["reason"] == "api_timeout" && r.state()["mode"] == "api");
    assert(r.c.handle("api", "target", b, r.t).second["error"] == "stale_epoch");
    r.tick();
    assert(r.c.handle("api", "target", r.target(1.), r.t).second["error"] == "target_too_far");
    r.tick();
    auto msg = r.target(.05);
    std::array<Fingers, 2> hands{};
    hands[0][0] = .1;
    assert(r.c.model(msg, r.t - 2.501, hands, r.t).second["error"] == "stale_sample");
    assert(r.c.model(msg, r.t, hands, r.t).first == 200);
    r.tick();
    assert(r.last.hands && r.last.hands->at(0)[0] == .1);
    auto last = r.last;
    r.mode("hold");
    assert(!r.c.permits(last, r.t));
    r.tick();
    assert(!r.last.hands);
}
void stop_only() {
    auto defaults = Control(false, 0).status(0);
    assert(defaults["mac_stop_only"] == true && defaults["mode"] == "vision" &&
           defaults["supervision_required"] == false);
    Rig r(false, true);
    auto e = r.c.epoch();
    assert(r.state()["vision_independent"] == true && r.state()["mac_online"] == false);
    for (const auto &action : {"supervise", "heartbeat", "release", "reset", "restart"})
        assert(r.api(action).first == 403);
    for (const auto &mode : {"hold", "vision", "api"})
        assert(r.api("mode", {{"mode", mode}}).first == 403);
    assert(r.state()["api_available"] == false);
    assert(r.c.handle("api", "target", r.target(), r.t).second["error"] == "api_unavailable");
    assert(r.c.handle("api", "stop", Json::object(), r.t).first == 403);
    assert(r.c.model(r.target(), r.t, std::nullopt, r.t).first == 409);
    assert(r.api("stop", {{"unknown", true}}).first == 400);
    assert(r.c.epoch() == e && r.writes == 0);
    r.tick(.03, true);
    assert(r.c.command("CMD_START", e, r.state()["sample"], r.t));
    assert(r.c.leave_standby(r.c.epoch(), r.t));
    assert(r.c.activate(r.c.epoch(), r.t, [] { return true; }));
    r.tick(.03, true);
    e = r.c.epoch();
    for (int i = 0; i < 45; ++i) {
        r.vision(.02);
        assert(r.api("status").second["epoch"] == e);
    }
    assert(r.c.following() && r.last.source == "vision");
    assert(r.api("stop").first == 200 && !r.c.permits(r.last, r.t));
    assert(r.state()["locked"] == true && r.state()["reason"] == "mac_stop");
    assert(!r.c.vision(e, {}, r.t, r.t) && r.api("reset").first == 403);
    for (int i = 0; i < 45; ++i) {
        r.tick(.03, true);
        assert(r.last.source == "hold" && r.last.q == r.f.q && !r.last.hands);
    }
    assert(!r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
    assert(r.state()["hold_confirmed"] == true && r.state()["can_reset"] == false);
}
void resume_standby() {
    Rig cold(true, true);
    cold.api("stop");
    assert(cold.state()["can_resume"] == false);
    cold.tick(.03, true);
    auto resume = [](Rig &r) {
        return r.c.command("CMD_RESUME", r.c.epoch(), r.state()["sample"], r.t);
    };
    assert(cold.state()["can_resume"] == true && cold.writes == 0);
    auto generation = cold.c.epoch(), sample = cold.state()["sample"].get<Id>();
    assert(!cold.c.command("CMD_RESUME", generation, sample, cold.t, true));
    cold.api("stop");
    cold.tick(.03, true);
    assert(!cold.c.command("CMD_RESUME", generation, sample, cold.t));
    assert(!cold.c.command("CMD_RESUME", cold.c.epoch(), sample, cold.t));
    sample = cold.state()["sample"];
    for (int i = 0; i < 25; ++i)
        cold.tick(.03, true);
    assert(!cold.c.command("CMD_RESUME", cold.c.epoch(), sample, cold.t));
    assert(resume(cold) && !resume(cold));
    assert(cold.state()["reason"] == "vision_resume" && cold.state()["vision_online"] == false &&
           cold.writes == 0 && cold.state()["api_available"] == false);
    cold.tick();
    assert(!cold.c.command("CMD_START", cold.c.epoch(), cold.state()["sample"], cold.t));
    cold.tick(.03, true);
    assert(cold.c.command("CMD_START", cold.c.epoch(), cold.state()["sample"], cold.t));
    assert(cold.c.leave_standby(cold.c.epoch(), cold.t));
    cold.api("stop");
    cold.tick();
    assert(!resume(cold)); // Initialization in progress.
    Rig warm(true, true);
    warm.follow();
    warm.vision(.02);
    warm.api("stop");
    warm.f.dq[0] = .2;
    warm.tick();
    assert(!resume(warm));
    warm.f.dq[0] = 0;
    warm.tick();
    assert(resume(warm) && !warm.c.following() && warm.state()["api_available"] == false);
    warm.tick();
    assert(warm.last.source == "hold" && !warm.last.hands && warm.state()["api_available"] == true);
    warm.api("stop");
    warm.tick();
    warm.f.stamp = warm.t += .03;
    assert(!warm.c.step(warm.f, warm.t, [](Output &) { return false; }));
    warm.tick();
    warm.api("stop");
    warm.tick();
    assert(warm.state()["reason"] == "writer_failed" && !resume(warm));
    Rig maintenance(true, true);
    maintenance.c.fault("maintenance_lock", maintenance.t);
    maintenance.api("stop");
    maintenance.tick();
    assert(!resume(maintenance));
    Rig legacy(true);
    legacy.api("stop");
    legacy.tick();
    assert(!resume(legacy));
}
void automatic_api() {
    Rig r(true, true);
    auto submit = [&](Json body) { return r.c.handle("api", "target", body, r.t); };
    r.follow();
    r.vision(.02);
    assert(!r.state()["api_available"].get<bool>() && submit(r.target()).second["error"] == "api_unavailable");
    assert(r.c.command("CMD_PAUSE_HOME", r.c.epoch(), r.state()["sample"], r.t));
    assert(submit(r.target()).second["error"] == "api_unavailable");
    assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
    assert(submit(r.target()).second["error"] == "api_unavailable");
    r.f.dq[0] = .3;
    r.tick();
    auto unstable = r.target();
    r.f.dq[0] = 0;
    r.tick();
    auto epoch = r.c.epoch();
    assert(r.state()["api_available"] == true && r.state()["mac_online"] == false);
    assert(submit(unstable).second["error"] == "stale_sample");
    assert(submit(r.target(.5)).second["error"] == "target_too_far");
    assert(submit(r.target(5.)).second["error"] == "invalid_target");
    assert(r.c.epoch() == epoch && r.state()["mode"] == "vision");
    auto held_target = r.target(.01);
    auto grant = submit(held_target);
    assert(grant.first == 200 && grant.second["mode"] == "api" && grant.second["epoch"] == epoch + 1);
    assert(grant.second["api_available"] == true && submit(held_target).second["error"] == "stale_epoch");
    Id recent = 0, expired = 0;
    for (int i = 2; i <= 190; ++i) {
        r.tick(.004, true);
        if (i == 2)
            expired = r.state()["sample"];
        if (i == 27)
            recent = r.state()["sample"];
        auto b = r.target(.01);
        b["seq"] = i;
        assert(submit(b).first == 200 && submit(b).second["error"] == "replay");
        assert(r.state()["mode"] == "api" && r.state()["api_online"] == true);
    }
    auto old = r.last;
    assert(old.source == "api" && !r.c.command("CMD_START", epoch, r.state()["sample"], r.t));
    auto old_request = r.target();
    assert(!r.c.command("CMD_START", r.c.epoch(), expired, r.t));
    assert(r.c.command("CMD_START", r.c.epoch(), recent, r.t));
    assert(r.state()["mode"] == "vision" && r.c.following() && !r.c.permits(old, r.t));
    assert(submit(old_request).second["error"] == "stale_epoch" && r.state()["api_online"] == false);
    assert(r.c.command("CMD_PAUSE", 0, 0, r.t));
    r.tick();
    assert(r.c.model(r.target(.02), r.t, std::nullopt, r.t).first == 200);
    for (int i = 0; i < 105; ++i)
        r.tick();
    assert(r.state()["mode"] == "vision" && r.state()["reason"] == "api_timeout" &&
           r.state()["api_online"] == false && r.last.source == "hold");
    for (double invalid : {.5, 5.}) {
        r.tick();
        assert(submit(r.target()).first == 200);
        r.tick();
        auto bad = r.target(invalid);
        bad["seq"] = 2;
        assert(submit(bad).first != 200 && r.state()["mode"] == "vision");
    }
    r.tick();
    assert(submit(r.target()).first == 200);
    r.api("stop");
    r.tick();
    assert(!r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
    assert(submit(r.target()).second["error"] == "locked");
}
void supervision() {
    Rig r(true);
    assert(r.state()["mode"] == "vision");
    r.tick(.03, true);
    assert(r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
    auto e = r.c.epoch();
    r.supervise();
    assert(e == r.c.epoch());
    for (int i = 0; i < 42; i++)
        r.tick(.03, true);
    assert(r.c.following() && r.state()["mac_online"] == false);
    Rig s;
    s.follow();
    for (int i = 0; i < 42; i++)
        s.tick(.03, true);
    assert(s.state()["reason"] == "mac_timeout");
    Rig w;
    w.follow();
    w.t += .16;
    assert(w.state()["reason"] == "feedback_timeout");
    assert(!w.c.permits(w.last, w.t));
    Rig z;
    z.follow();
    assert(!z.c.step(z.f, z.t));
    z.f.q[0] = NAN;
    z.f.stamp = z.t += .03;
    assert(!z.c.step(z.f, z.t) && z.state()["reason"] == "invalid_feedback");
}
void mac_activation() {
    // A Mac console may request the one-time controller activation that the
    // headset normally performs. It never moves the arms by itself.
    Rig r(true, true);
    assert(r.state()["can_activate_arms"] == true && r.state()["runtime_ready"] == false);
    assert(r.c.request_activation(r.t));
    assert(r.state()["activation_pending"] == true);
    assert(r.c.request_activation(r.t)); // idempotent while pending
    assert(r.c.activate(r.c.epoch(), r.t, [] { return true; }));
    assert(r.state()["runtime_ready"] == true && r.state()["activation_pending"] == false);
    assert(r.state()["can_activate_arms"] == false);
    r.tick();
    assert(r.last.source == "hold");
    // A stopped controller never accepts a new request.
    Rig s(true, true);
    s.api("stop");
    assert(s.state()["can_activate_arms"] == false && !s.c.request_activation(s.t));
}
void api_gravity_handoff() {
    Rig r(true, true);
    assert(r.c.request_activation(r.t));
    assert(r.c.activate(r.c.epoch(), r.t, [] { return true; }));
    r.tick();
    assert(r.last.source == "hold" && r.last.gravity_scale == 0);
    r.tick();
    assert(r.last.gravity_scale > 0 && r.last.gravity_scale <= .015 + eps);
    std::array<Fingers, 2> hands{};
    hands[1][1] = 1;
    const double stamp = r.t;
    assert(r.c.model(r.target(.12), stamp, hands, r.t).first == 200);
    for (int i = 0; i < 99; ++i) {
        const auto previous = r.last;
        r.f.q = previous.q;
        r.tick();
        assert(r.last.gravity_scale >= previous.gravity_scale);
        assert(r.last.gravity_scale - previous.gravity_scale <= .015 + eps);
        assert(distance(previous.q, r.last.q) <= .35 * .03 + eps);
    }
    const auto prior = r.last;
    assert(prior.source == "api" && prior.gravity_scale == 1 && prior.hands == hands);
    // The timeout may be triggered by a status read between writer ticks.
    r.f.q[0] = .085;
    r.tick(.015);
    r.t = stamp + n17_target_ttl + .001;
    assert(r.state()["reason"] == "api_timeout" && !r.c.permits(prior, r.t));
    r.tick();
    assert(r.last.source == "hold" && r.last.q == r.f.q && !r.last.hands && r.last.gravity_scale == 1);
    assert(r.state()["api_available"] && r.state()["hold_confirmed"]);
    r.f.q[0] += .0727203;
    r.tick();
    auto s = r.state();
    assert(!s["api_available"] && !s["hold_confirmed"] && s["hold_error_joint"] == "left_shoulder_pitch_joint");
    assert(s["hold_error_limit_rad"] == .06 && s["hold_speed_limit_rad_s"] == .15);
    assert(r.c.model(r.target(), r.t, hands, r.t).second["error"] == "api_unavailable");
    r.f.q[0] = .085 + .059;
    r.f.dq[13] = -.16;
    r.tick();
    assert(!r.state()["hold_confirmed"] && r.state()["hold_speed_joint"] == "right_wrist_yaw_joint");
    assert(r.state()["hold_speed_rad_s"] == .16);
    r.f.dq[13] = 0;
    r.tick();
    assert(r.state()["api_available"]);
    assert(r.c.model(r.target(.1), r.t, hands, r.t).first == 200);
    r.tick();
    r.tick();
    auto too_far = r.target(-.35);
    too_far["seq"] = 2;
    auto denied = r.c.model(too_far, r.t, hands, r.t);
    assert(denied.second["error"] == "target_too_far" && denied.second["selected_delta_rad"] > .40);
    assert(denied.second["selected_joint"] == "left_shoulder_pitch_joint");
    r.tick();
    assert(r.last.source == "hold" && r.last.gravity_scale == 1 && !r.last.hands);
    r.tick(.03, true);
    assert(r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
    r.tick(.03, true);
    assert(r.last.source == "hold" && r.last.gravity_scale == 1);
    r.vision(.12);
    assert(r.last.gravity_scale == 1 && r.last.source == "vision");
    r.api("stop");
    r.tick();
    assert(r.state()["locked"] && r.last.gravity_scale == 0 && r.last.effort == Arm{} && !r.last.hands);
}
void smooth_move() {
    // A single move target may sit far from the current pose; the writer's
    // rate bound still limits the motion, and the target ends on arrival.
    Rig r(true, true);
    assert(r.c.request_activation(r.t));
    assert(r.c.activate(r.c.epoch(), r.t, [] { return true; }));
    r.tick();
    r.tick();
    assert(r.state()["hold_confirmed"] == true);
    auto s = r.state();
    Arm goal{};
    goal[3] = .30; // far beyond the .12 rad interactive first step
    Json move{{"epoch", s["epoch"]}, {"sample", s["sample"]}, {"q", goal}};
    auto granted = r.c.handle("api", "move", move, r.t);
    assert(granted.first == 200 && granted.second["moving"] == true &&
           granted.second["api_online"] == true);
    auto again = move;
    again["epoch"] = r.c.epoch(); // the claim advanced the epoch
    assert(r.c.handle("api", "move", again, r.t).second["error"] == "replay");
    assert(r.c.handle("api", "target",
                      {{"epoch", r.c.epoch()}, {"sample", s["sample"]}, {"seq", 1},
                       {"q", Json(goal)}},
                      r.t)
               .second["error"] == "replay"); // the sample is consumed
    // The writer approaches at 0.35 rad/s while the simulated body follows.
    for (int i = 0; i < 60 && r.state()["reason"] != "api_move_done"; ++i) {
        r.f.q = r.last.q;
        r.tick();
    }
    auto done = r.state();
    assert(done["reason"] == "api_move_done" && done["moving"] == false &&
           done["api_online"] == false && done["hold_confirmed"] == true);
    auto support = r.last.gravity_scale;
    r.tick();
    assert(support > 0 && r.last.gravity_scale >= support && !r.last.hands);
    r.api("stop");
    r.tick();
    assert(r.last.gravity_scale == 0 && r.last.effort == Arm{});
    // A stopped controller rejects moves like any other action.
    Rig z(true, true);
    z.api("stop");
    assert(z.c.handle("api", "move",
                      {{"epoch", z.c.epoch()}, {"sample", z.state()["sample"]}, {"q", Json(goal)}}, z.t)
               .second["error"] == "locked");
}
void timed_model() {
    Rig r(true, true);
    r.activate_api();
    const auto ids = r.plan_ids();
    const double stamp = r.t;
    ModelPlan plan{};
    for (size_t i = 0; i < plan.size(); ++i) {
        // Rows 0..9 have already elapsed by the time this prediction arrives.
        plan[i].q[0] = i < 10 ? -.2 : .005 * double(i - 10);
        plan[i].q[1] = .38; // Far enough to still be moving at the hard cutoff.
        plan[i].hands = Hands{};
        (*plan[i].hands)[0][2] = 1.;
    }
    for (int i = 0; i < 10; ++i)
        r.tick(.05);
    r.tick(.005);
    const auto no_feedback = r.c.model_plan(ids, stamp, plan, std::nullopt, r.t);
    assert(no_feedback.second["error"] == "hand_feedback_expired");
    auto bad = plan;
    bad[15].q[13] = .41;
    auto denied = r.c.model_plan(ids, stamp, bad, Hands{}, r.t);
    assert(denied.second["error"] == "target_too_far" && denied.second["step"] == 15);
    assert(r.state()["mode"] == "vision" && r.state()["epoch"] == ids["epoch"]);
    bad = plan;
    (*bad.back().hands)[1][5] = NAN;
    assert(r.c.model_plan(ids, stamp, bad, Hands{}, r.t).second["error"] == "invalid_finger");
    assert(r.c.model_plan(ids, r.t - .801, plan, Hands{}, r.t).second["error"] == "horizon_elapsed");
    auto accepted = r.c.model_plan(ids, stamp, plan, Hands{}, r.t);
    assert(accepted.first == 200 && accepted.second["step"] == 10 && accepted.second["hands"] == true);
    const double begin = r.t;
    double finger = 0;
    for (int i = 0; i < 16; ++i) {
        const auto last = r.last;
        r.f.q = last.q;
        r.c.hand_feedback(Hands{}, r.t);
        r.tick();
        assert(distance(last.q, r.last.q) <= .35 * .03 + eps && r.last.q[0] >= last.q[0]);
        if (i == 0)
            continue; // first hold after API claim
        assert(r.last.source == "api" && r.last.hands && r.last.valid_until <= stamp + n17_playback_limit);
        assert((*r.last.hands)[0][2] >= finger && (*r.last.hands)[0][2] <= finger + .03 + eps);
        finger = (*r.last.hands)[0][2];
        if (i >= 4) {
            // Half-second MPS latency: interpolate through the next inference
            // interval even after stamp+.8, without replaying rows 0..9.
            const auto age = begin - stamp;
            const double x = age + (.8 - age) * (r.t - begin) / (age + .1);
            assert(std::abs(r.last.q[0] - .005 * (x / .05 - 10)) < eps);
        }
    }
    assert(r.t > stamp + .8 && finger > .4);
    const Output previous = r.last;
    assert(r.c.permits(previous, r.t));
    // A replanning update starts from the successful writes, even if the
    // measured finger position lags and the new prediction reverses.
    for (auto &p : plan) {
        p.q[0] = -.01;
        p.q[1] = .35;
        (*p.hands)[0][2] = 0;
    }
    const double stamp2 = r.t - .65;
    const auto second = r.plan_ids(2);
    assert(r.c.model_plan(second, stamp2, plan, Hands{}, r.t).first == 200);
    assert(!r.c.permits(previous, r.t)); // same epoch, different API sample
    assert(r.c.model_plan(second, stamp2, plan, Hands{}, r.t).second["error"] == "replay");
    r.f.q = previous.q;
    r.tick(.01);
    assert(r.last.q[0] < previous.q[0] && r.last.q[0] > previous.q[0] - .0035);
    assert(r.last.hands && (*r.last.hands)[0][2] >= finger - .01 - eps);
    assert(std::abs(r.last.valid_until - (stamp2 + n17_playback_limit)) < eps);
    Output final{};
    while (r.t < stamp2 + n17_playback_limit) {
        final = r.last;
        r.f.q = final.q;
        r.c.hand_feedback(Hands{}, r.t);
        r.tick();
    }
    assert(!r.c.permits(final, r.t) && !r.last.hands && r.last.q == final.q && r.last.q[1] < .35);
    for (int i = 0; i < 10; ++i) {
        r.f.q = r.last.q;
        r.tick();
        assert(r.last.q == final.q && !r.last.hands && r.state()["api_online"] == true);
    }
    while (r.t < stamp2 + n17_target_ttl)
        r.tick();
    assert(r.last.source == "hold" && r.state()["reason"] == "api_timeout");
}
void skipped_model_tail(bool skip_frozen) {
    Rig r(true, true);
    r.activate_api();
    const double stamp = r.t;
    ModelPlan plan{};
    for (auto &row : plan) {
        row.q[0] = .02;
        row.q[7] = .05;
        row.hands = Hands{};
        (*row.hands)[0][2] = .4;
    }
    assert(r.c.model_plan(r.plan_ids(), stamp, plan, Hands{}, r.t).first == 200);
    auto tick = [&] {
        r.c.hand_feedback(Hands{}, r.t);
        r.tick();
    };
    while (r.t + .06 < stamp + n17_plan_horizon)
        tick();
    const auto sent = r.last;
    assert(sent.source == "api" && sent.hands && sent.q[0] > 0 && sent.q[7] > 0);
    // The final sample expires in the writer, after the planner accepted it.
    r.c.hand_feedback(Hands{}, r.t);
    r.f.stamp = r.t = sent.valid_until - .001;
    bool skipped = false;
    assert(!r.c.step(r.f, r.t, [&](Output &out) {
        assert(out.source == "api" && out.hands && out.valid_until == sent.valid_until);
        skipped = true;
        return Publication::skipped;
    }));
    assert(skipped);
    // Feedback differs both from the initial pose and the last successful command.
    r.f.q[0] = .01;
    r.f.q[7] = .03;
    tick();
    assert(r.last.source == "api" && r.last.q == sent.q && !r.last.hands);
    const auto deadline = r.last.valid_until;
    assert(std::abs(deadline - (stamp + n17_target_ttl)) < eps);
    if (skip_frozen) {
        // A later missed write may already have switched the source to hold.
        // The API timeout must still refresh both arms from measured joints.
        r.t += .03;
        r.f.stamp = r.t;
        assert(!r.c.step(r.f, r.t, [](Output &) { return Publication::skipped; }));
    }
    while (r.t + .03 < deadline) {
        tick();
        assert(r.last.source == (skip_frozen ? "hold" : "api"));
        assert(r.last.q == sent.q && !r.last.hands);
    }
    tick();
    assert(r.state()["reason"] == "api_timeout");
    assert(r.last.source == "hold" && r.last.q == r.f.q && !r.last.hands);
    tick();
    assert(r.last.q == r.f.q && !r.last.hands);
}
void preset_feedback() {
    Arm initial{};
    initial[2] = -.19;
    initial[9] = .09;
    Rig r(true, true, initial);
    r.activate_api();
    Hands measured{};
    measured[0].fill(.85);
    measured[1].fill(.72);
    const auto old = r.preset_request("model");
    for (int i = 0; i < 8; ++i)
        r.tick();
    assert(r.c.preset(old, measured, r.t).second["error"] == "stale_sample");
    assert(r.c.preset(r.preset_request("model"), measured, r.t).first == 200);
    assert(r.state()["model_reset_pending"] == true);
    r.tick();
    r.c.hand_feedback(measured, r.t);
    r.tick();
    const Output moving = r.last;
    assert(moving.hands && r.c.permits(moving, r.t));
    assert(r.c.preset(r.preset_request("sides"), std::nullopt, r.t).first == 409);
    assert(r.c.handle("api", "target", r.target(), r.t).first == 409);
    r.c.hand_feedback(std::nullopt, r.t);
    assert(!r.c.permits(moving, r.t) && r.state()["reason"] == "hand_feedback_expired");
    r.tick();
    assert(r.last.source == "hold" && !r.last.hands && r.state()["moving"] == false);
    assert(r.c.model_plan(r.plan_ids(), r.t, ModelPlan{}, std::nullopt, r.t).second["error"] ==
           "model_reset_pending");
    // One obstructed pinky must prevent a successful completion report.
    assert(r.c.preset(r.preset_request("model"), measured, r.t).first == 200);
    for (int i = 0; i < 510; ++i) {
        r.f.q = r.last.q;
        if (r.last.hands)
            measured = *r.last.hands;
        measured[1][5] = .061;
        r.c.hand_feedback(measured, r.t);
        r.tick();
        assert(r.state()["reason"] != "api_move_done");
        assert(r.state()["model_reset_pending"] == true || r.state()["model_pose_warning"] == true);
    }
    assert(r.state()["reason"] == "api_pose_warning" && !r.last.hands);
    assert(r.state()["model_reset_pending"] == false && r.state()["model_pose_warning"] == true);
    measured[0].fill(.9);
    measured[1].fill(.8);
    assert(r.c.preset(r.preset_request("model"), measured, r.t).first == 200);
    assert(r.state()["model_pose_warning"] == false);
    Hands last = measured;
    for (int i = 0; i < 100 && r.state()["moving"] == true; ++i) {
        r.f.q = r.last.q;
        r.c.hand_feedback(measured, r.t);
        r.tick();
        if (!r.last.hands)
            continue;
        for (size_t side = 0; side < 2; ++side)
            for (size_t j = 0; j < 6; ++j) {
                const auto x = (*r.last.hands)[side][j];
                assert(x <= last[side][j] && last[side][j] - x <= .03 + eps);
                measured[side][j] = std::max(.05, x);
            }
        last = *r.last.hands;
    }
    const Arm forward{-.055, .145, -.015, -.090, -.140, .030, .055,
                      -.055, -.145, .015, -.090, .140, .030, -.055};
    assert(last == Hands{} && distance(r.last.q, forward) < eps);
    assert(r.state()["move_preset"] == "model" && r.state()["model_reset_pending"] == false);
    assert(r.state()["reason"] == "api_move_done" && r.state()["hold_confirmed"] == true);
    assert(r.c.preset(r.preset_request("sides"), std::nullopt, r.t).first == 200);
    for (int i = 0; i < 250 && r.state()["moving"] == true; ++i) {
        r.f.q = r.last.q;
        r.tick();
        assert(!r.last.hands && distance(r.f.q, r.last.q) <= .35 * .03 + eps);
    }
    assert(r.state()["move_preset"] == "sides" && r.state()["reason"] == "api_move_done");
    assert(r.last.q[1] == .35 && r.last.q[8] == -.35 && r.last.q[3] == 1.22 && r.last.q[10] == 1.22);
}
void plan_revocation() {
    for (const bool stop : {false, true}) {
        Rig r(true, true);
        r.activate_api();
        ModelPlan plan{};
        for (auto &row : plan)
            row.q[2] = .12;
        assert(r.c.model_plan(r.plan_ids(), r.t, plan, std::nullopt, r.t).first == 200);
        r.tick();
        r.tick(.03, true);
        const auto issued = r.last;
        assert(issued.source == "api" && issued.q[2] > 0);
        if (stop)
            assert(r.api("stop").first == 200);
        else
            assert(r.c.command("CMD_START", r.c.epoch(), r.state()["sample"], r.t));
        assert(!r.c.permits(issued, r.t));
        r.tick();
        assert(r.last.source == "hold" && r.last.q == r.f.q && !r.last.hands);
    }
}
#ifndef G1_WITH_DDS
void manual_upper_timeout() {
    ManualRig r("full");
    assert(r.request("manual_vla", {{"enabled", true}}).first == 200);
    // Operator keepalives must not keep a stalled model grant alive.
    for (int i = 0; i < 105; ++i) {
        r.tick();
        if (i % 12 == 10)
            assert(r.request("manual_keepalive").first == 200);
    }
    assert(r.status()["vla_enabled"] == false && r.status()["upper_ready"] == true);

    // Conversely, fresh predictions must not keep a disconnected owner's
    // manual session alive. No lower-body target survives the lost grant.
    assert(r.request("manual_vla", {{"enabled", true}}).first == 200);
    ModelPlan plan{};
    for (auto &point : plan)
        point.hands.emplace();
    const auto epoch = r.c.epoch();
    for (int i = 1; i <= 27; ++i) {
        r.tick();
        const Json ids{{"epoch", epoch}, {"sample", r.fields()["sample"]}, {"seq", i}};
        assert(r.c.model_plan(ids, r.t, plan, r.reading.fingers, r.t).first == 200);
    }
    r.tick();
    r.tick();
    assert(r.c.epoch() != epoch && r.status()["mode"] == "off");
    assert(!r.last.lower && r.last.source == "hold");
}
void manual_upper_streams(const std::string &mode, bool low, bool three_views) {
    ManualRig r(mode, low);
    const auto initial = r.status();
    assert(initial["upper_supported"] == true && initial["upper_ready"] == true);
    assert(initial["joints"][15]["writable"] == true && initial["joints"][40]["writable"] == true);
    assert(initial["joints"][3]["writable"] == (mode == "full"));
    assert(initial["waist_hold"] == (mode == "mobile"));
    assert(r.device.arms_only == (low && mode == "upper"));
    assert(r.device.all_joints == (mode == "full"));
    assert(r.request("manual_joint", {{"joint", 15}, {"angle_deg", 1.}}).first == 200);
    r.tick();
    assert(r.last.q[0] > 0);
    if (mode == "full") {
        // An unfinished lower-body command must not continue during the grant.
        assert(r.request("manual_joint", {{"joint", 3}, {"angle_deg", 25.}}).first == 200);
        r.tick();
        assert(r.last.lower && (*r.last.lower)[3] > .2);
    }
    const auto lower = r.last.lower;
    const auto waist = r.last.waist;
    Json grant{{"enabled", true}};
    if (three_views)
        grant["profile"] = "checkpoint-12000";
    auto foreign = grant;
    foreign["client"] = std::string(32, 'b');
    assert(r.request("manual_vla", foreign).second.at("error") == "manual_owned");
    assert(r.request("manual_vla", grant).first == 200);
    assert(r.status()["vla_enabled"] == true && r.status()["joints"][15]["writable"] == false);
    ModelPlan plan{};
    for (auto &p : plan) {
        p.q[1] = .08;
        p.hands.emplace();
        (*p.hands)[1][3] = .13;
    }
    const auto send = [&](int seq) {
        Json ids{{"epoch", r.c.epoch()}, {"sample", r.fields()["sample"]}, {"seq", seq}};
        if (three_views)
            ids["profile"] = "checkpoint-12000";
        return r.c.model_plan(ids, r.t, plan, r.reading.fingers, r.t);
    };
    assert(send(1).second.at("error") == "replay"); // pre-grant observation
    r.tick();
    assert(r.request("manual_joint", {{"joint", 15}, {"angle_deg", 2.}}).first == 409);
    assert(r.request("manual_mode", {{"mode", "upper"}}).first == 409);
    assert(r.request("manual_pose", {{"preset", "checkpoint-12000"}}).first == 409);
    assert(send(1).first == 200 && send(1).second.at("error") == "replay");
    assert(r.status()["vla_active"] == true);
    for (int i = 0; i < 5; ++i) {
        r.tick();
        assert(r.last.source == "manual" && r.last.arm_sdk != low);
        assert(r.last.lower == lower && r.last.waist == waist);
        assert(low ? r.last.gravity_scale > 0 : r.last.arm_weight == 1);
    }
    assert(r.last.q[1] > 0 && r.last.hands && (*r.last.hands)[1][3] > 0);
    assert(r.gait.moves == 0 && r.gait.jogs == 0);
    assert(r.request("manual_vla", {{"enabled", false}}).first == 200);
    const auto held = r.last.q;
    r.tick();
    assert(r.last.q == held && r.last.lower == lower && r.last.waist == waist);
    assert(send(2).first == 409 && r.status()["vla_enabled"] == false);

    // Positioning and its cancellation use the same manual writer, including
    // on low-level devices with no walking odometer or gait-still signal.
    assert(r.request("manual_pose", {{"preset", "checkpoint-12000"}}).first == 200);
    for (int i = 0; i < 10; ++i)
        r.tick();
    assert(r.status()["model_positioning"] == true && r.last.lower == lower);
    assert(r.request("manual_hold").first == 200);
    r.tick();
    assert(r.status()["model_positioning"] == false && r.status()["mode"] == mode);
    assert(r.request("manual_vla", grant).first == 200);
    r.tick();
    plan.back().q[1] = .75;
    assert(send(1).second.at("error") == "target_too_far");
    assert(r.status()["vla_enabled"] == false && r.status()["ready"] == true);
    r.tick();
    assert(r.request("manual_vla", grant).first == 200);
    r.tick();
    plan.back().q[1] = .08;
    assert(send(1).first == 200);
    r.reading.finger_data[1]->reserve[3][1] = 1;
    r.tick();
    assert(r.status()["finger_fault_paused_vla"] == true && r.status()["vla_enabled"] == false);
    assert(r.request("manual_vla", grant).second.at("error") == "finger_fault");
    const auto issued = r.last;
    assert(r.request("manual_estop").first == 200);
    assert(!r.c.permits(issued, r.t) && r.status()["upper_ready"] == false);
}
#endif
} // namespace
int main() {
#ifndef G1_WITH_DDS
    manual_upper_timeout();
    for (bool triple : {false, true}) {
        manual_upper_streams("upper", true, triple);
        manual_upper_streams("upper", false, triple);
        manual_upper_streams("mobile", false, triple);
        manual_upper_streams("full", true, triple);
    }
#endif
    driver_limits();
    driver_endpoints();
    vision_wrist_endpoint();
    authority();
    stop_only();
    resume_standby();
    automatic_api();
    tracking();
    moving_vision_hold();
    frame_deadlines();
    return_home();
    headset_presets();
    return_with_head_only();
    interrupted_return();
    capture_measured_pose();
    custom_return();
    headset_emergency();
    policy();
    supervision();
    mac_activation();
    api_gravity_handoff();
    smooth_move();
    timed_model();
    skipped_model_tail(false);
    skipped_model_tail(true);
    preset_feedback();
    plan_revocation();
    std::cout << "Control state transitions verified\n";
}
