// Memory-only handoffs. Inject feedback independently of the command echo.
#include "manual_fixture.hpp"
#include "tracking_fixture.hpp"
#include <iostream>

#ifndef G1_WITH_DDS
using namespace g1;
namespace {
void shoulder(ManualRig &r, double q) {
    r.reading.body.q[0] = (*r.reading.body.joints)[15] = q;
}
Reply select(ManualRig &r, const std::string &name) {
    return r.request("manual_mode", {{"mode", name}, {"direct", true}, {"supported", true}, {"grounded", true}});
}
void pose(ManualRig &r) {
    auto event = tracking_fixture::camera();
    event["ts"] = static_cast<Id>(std::round(r.t * 1000));
    event["manual_epoch"] = r.c.epoch();
    event["manual_runtime"] = r.fields()["runtime_id"];
    assert(r.c.headset_frame(event, r.t, r.t));
}
void smooth(const std::string &to, bool headset, bool retake = false) {
    ManualRig r("mobile");
    r.gait.allow_low_transition = true;
    const auto inject = [&] {
        shoulder(r, .06);
        (*r.reading.body.joints)[12] = -.01;
    };
    inject();
    r.tick();
    inject();
    const auto old = r.fields();
    if (headset) {
        pose(r);
        const auto verb = to == "mobile" ? "CMD_MOBILE" : "CMD_UPPER";
        assert(r.c.headset_command(verb, r.c.epoch(), old.at("sample"), r.t, r.device, &r.reading));
    } else if (retake) {
        assert(r.request("manual_retake", {{"mode", to}}).first == 200);
    } else {
        assert(select(r, to).first == 200);
    }
    const auto s = r.status();
    assert(s.at("switching") && !s.at("ready") && s.at("gait_reason") == "handoff_smoothing");
    assert(r.c.epoch() != old.at("epoch") && r.request("manual_keepalive", old).first == 409);
    assert(!r.c.following());
    for (int i = 0; i < 3; ++i) {
        assert(r.tick());
        assert(r.last.q[0] == 0 && r.last.arm_weight == 1);
        if (to != "upper")
            assert(r.last.waist && r.last.waist->at(0) == .03);
    }
    double prev = 0, speed = 0;
    Json delayed;
    for (int i = 0; i < 34; ++i) {
        if (headset)
            pose(r);
        else
            assert(r.request("manual_keepalive").first == 200);
        if (i == 20)
            delayed = r.fields();
        if (i < 30) {
            assert(!r.status().at("ready") && r.status().at("switching"));
            assert(select(r, "mobile").first == 409);
            assert(r.request("manual_joint", {{"joint", 15},{"angle_deg", 2.}}).first == 409);
            assert(r.request("manual_move", {{"distance_m", .05},{"yaw_deg", 0.}}).first == 409);
            assert(!r.c.headset_command("CMD_START", r.c.epoch(), r.fields()["sample"], r.t, r.device, &r.reading));
        }
        // Noisy measurements cannot change the frozen endpoint.
        shoulder(r, prev + (i % 2 ? .004 : -.003));
        assert(r.tick());
        const double q = r.last.q[0], v = (q - prev) / .03;
        assert(q >= prev && q <= .06 && v <= .10001);
        assert(std::abs(v - speed) / .03 <= .445);
        if (i == 0)
            assert(q == 0);
        if (i == 15)
            assert(std::abs(q - .03) < 1.e-8);
        if (i < 30)
            assert(r.last.arm_weight == 1);
        if (to != "upper")
            assert(r.last.waist && std::abs(r.last.waist->at(0) - (.03 - q * 2. / 3.)) < 1.e-8);
        assert(!r.last.hands && !r.last.lower && !r.gait.jogs && !r.gait.moves);
        prev = q;
        speed = v;
    }
    assert(std::abs(prev - .06) < 1.e-8);
    if (to == "sport" || to == "full") {
        assert(!r.status().at("ready") && r.last.arm_weight < 1);
        for (int i = 0; i < 40 && r.last.arm_weight > 0; ++i) {
            assert(r.request("manual_keepalive").first == 200);
            assert(r.tick() && r.last.q[0] == prev);
        }
        assert(r.last.arm_weight == 0);
        if (to == "full") {
            assert(r.tick() && r.gait.state.switching);
            auto &g = r.gait.state;
            g.low = g.handoff_done = true;
            g.ai = g.ready = g.switching = g.sdk_authority = false;
            g.fsm = -1;
            assert(r.tick() && r.tick() && r.status().at("ready"));
            // Full-body waist movement can legitimately exceed the former
            // SDK anchor's tracking window. It now has its own bounded writer.
            assert(r.request("manual_joint", {{"joint",12}, {"angle_deg",10.}}).first == 200);
            for (int i = 0; i < 55; ++i) {
                assert(r.request("manual_keepalive").first == 200);
                assert(r.tick() && r.last.lower && !r.last.waist && !r.last.arm_sdk);
            }
            assert(r.last.lower->at(12) > .17 && r.status().at("ready"));
        }
        return;
    }
    assert(r.status().at("ready") && !r.status().at("switching"));
    if (!headset) {
        auto stale = delayed;
        stale["mode"] = "off";
        assert(r.request("manual_mode", stale).second.at("error") == "stale_sample");
        stale["mode"] = to;
        assert(r.request("manual_retake", stale).second.at("error") == "stale_sample");
    }
    delayed.update(Json{{"joint", 15}, {"angle_deg", 0.}});
    assert(r.request("manual_joint", delayed).first == 409);
    // Another handoff with fresh sag must not ratchet the same axis down.
    shoulder(r, prev + .03);
    if (headset) {
        auto claim = Json{{"mode","upper"},{"direct",true},{"takeover",true}};
        assert(r.request("manual_mode", claim).first == 200);
    } else {
        assert(select(r, "upper").first == 200);
    }
    assert(r.tick() && r.last.q[0] == prev && r.status().at("ready"));
}
void low() {
    ManualRig r("full");
    (*r.reading.body.joints)[3] = .17;
    shoulder(r, -.03);
    assert(select(r, "full").first == 200);
    assert(r.tick() && r.last.lower && r.last.lower->at(3) == .2 && r.last.q[0] == 0);
    for (int i = 0; i < 34; ++i) {
        assert(r.request("manual_keepalive").first == 200 && r.tick());
        assert(r.last.lower && std::abs(r.last.lower->at(3) - .2 - r.last.q[0]) < 1.e-8);
    }
    assert(r.status().at("ready") && std::abs(r.last.lower->at(3) - .17) < 1.e-8);
}
void reject_and_stop() {
    for (double q : {.061, .11, std::numeric_limits<double>::quiet_NaN()}) {
        ManualRig r("mobile");
        const auto e = r.c.epoch();
        shoulder(r, q);
        assert(select(r, "upper").first == 409 && r.c.epoch() == e);
        assert(r.request("manual_retake", {{"mode", "mobile"}}).first == 409);
    }
    for (const bool disconnect : {false, true}) {
        ManualRig r("mobile");
        shoulder(r, .04);
        pose(r);
        assert(r.c.headset_command("CMD_UPPER", r.c.epoch(), r.fields()["sample"], r.t, r.device, &r.reading));
        for (int i = 0; i < 10; ++i) {
            assert(r.tick());
            pose(r);
        }
        const auto last = r.last.q[0];
        assert(last > 0 && last < .04);
        if (disconnect) {
            r.c.pulse(r.t, false, r.t, false);
            shoulder(r, last + .03);
            assert(r.tick() && r.last.arm_weight < 1 && r.last.q[0] == last);
            assert(r.status().at("reason") == "transition_lease_lost");
        } else {
            r.gait.state.sdk_authority = false;
            r.tick();
            assert(r.last.arm_sdk && r.last.arm_weight == 0);
            assert(r.status().at("reason") == "gait_lost");
        }
    }
    for (int trial = 0; trial < 4; ++trial) {
        ManualRig r("mobile");
        shoulder(r, .04);
        assert(select(r, "upper").first == 200);
        for (int i = 0; i < 8; ++i) {
            assert(r.tick());
            if (trial != 0)
                assert(r.request("manual_keepalive").first == 200);
        }
        const double q = r.last.q[0];
        assert(trial == 0 ? q == 0 : q > 0 && q < .04);
        if (trial == 1)
            assert(r.request("manual_estop").first == 200);
        if (trial == 2)
            r.reading.joint_data->dq[4] = .20;
        if (trial == 3)
            assert(r.request("manual_stop").first == 200);
        for (int i = 0; i < 50; ++i) {
            r.tick();
            assert(r.last.q[0] <= q + 1.e-8);
        }
        assert(!r.c.following() && !r.gait.jogs && !r.gait.moves);
        if (trial == 1)
            assert(r.status()["locked"]);
    }
}
} // namespace
#endif
int main() {
#ifndef G1_WITH_DDS
    for (auto to : {"upper", "mobile", "sport", "full"})
        smooth(to, false);
    smooth("mobile", false, true);
    smooth("mobile", true);
    smooth("upper", true);
    low();
    reject_and_stop();
    std::cout << "Bounded mode handoffs and interrupted alignment passed.\n";
#endif
}
