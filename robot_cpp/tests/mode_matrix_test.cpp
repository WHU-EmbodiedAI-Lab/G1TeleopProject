// Cross every owner and target using the real mode, tracking and watchdog
// code. Only gait completion and the sensor echo are simulated.
#include "manual_fixture.hpp"
#include "tracking_fixture.hpp"
#include <iostream>

#ifndef G1_WITH_DDS
using namespace g1;
namespace {
struct Choice { const char *name, *verb; };
constexpr Choice modes[] = {{"upper", "CMD_UPPER"}, {"mobile", "CMD_MOBILE"},
                            {"full", "CMD_FULL"}, {"sport", "CMD_SPORT"}};
void pose(ManualRig &r) {
    auto frame = tracking_fixture::camera();
    frame["ts"] = static_cast<Id>(std::round(r.t * 1000));
    frame["manual_epoch"] = r.c.epoch();
    frame["manual_runtime"] = r.fields().at("runtime_id");
    assert(r.c.headset_frame(frame, r.t, r.t));
}

void settle(ManualRig &r, const Choice &choice, bool headset) {
    auto &g = r.gait.state;
    const auto epoch = r.c.epoch();
    // Longer than either original lease or SDK ramp. The other client
    // never renews, even during the simulated vendor transition.
    for (int i = 0; i < 85; ++i) {
        r.tick();
        assert(r.c.epoch() == epoch && !r.c.following() && !r.gait.moves && !r.gait.jogs);
        if (g.switching) {
            g.low = std::string(choice.name) == "full";
            g.ai = g.ready = g.sdk_authority = !g.low;
            g.fsm = g.low ? -1 : 501;
            g.handoff_done = g.still = g.odometry = true;
            g.switching = false;
        }
        if (headset)
            pose(r);
        else if (i % 6 == 0)
            assert(r.request("manual_keepalive").first == 200);
    }
    const auto s = r.status();
    assert(s.at("mode") == choice.name && s.at("ready") && !s.at("switching"));
    assert(s.at("vision_owns_mode") == headset && !s.at("head_follow"));
    assert(!r.last.hands);
}

void lower_continuity() {
    ManualRig r("full");
    auto &knee = r.reading.body.joints->at(3);
    settle(r, modes[2], false);
    knee = .13; // newer than the last writer tick
    assert(!r.c.status(r.t, &r.reading).at("vision_can_takeover"));
    pose(r);
    assert(!r.c.headset_command("CMD_UPPER", r.c.epoch(), r.fields().at("sample"), r.t, r.device, &r.reading));
    knee = .17;
    assert(r.c.status(r.t, &r.reading).at("vision_can_takeover"));
    assert(r.request("manual_mode", {{"mode","upper"}, {"direct",true}, {"supported",true}}).first == 200);
    assert(r.tick() && r.last.lower && r.last.lower->at(3) == .2);
    assert(!r.status().at("joints").at(3).at("writable"));
    assert(r.request("manual_joint", {{"joint",3}, {"angle_deg",20.}}).first == 409);
    knee = .17;
    assert(r.request("manual_mode", {{"mode","full"}, {"direct",true}, {"supported",true}}).first == 200);
    assert(r.tick() && r.last.lower && r.last.lower->at(3) == .2);
    double last = .2;
    for (int i = 0; i < 35; ++i) {
        assert(r.request("manual_keepalive").first == 200 && r.tick());
        assert(r.last.lower);
        const double q = r.last.lower->at(3);
        assert(q <= last && last - q <= .003);
        last = q;
    }
    assert(std::abs(last - .17) < 1.e-8);
    r.gait.state.odometry = r.gait.state.still = true;
    knee = .14;
    assert(r.request("manual_mode", {{"mode","mobile"}, {"direct",true},
                                     {"grounded",true}, {"supported",true}}).first == 200);
    assert(r.tick() && r.last.lower && r.last.lower->at(3) == last && !r.device.disarms);

    ManualRig arms("upper", true);
    assert(arms.tick() && !arms.last.lower); // upper alone must not enable leg slots

    ManualRig mobile("mobile");
    assert(mobile.c.status(mobile.t, &mobile.reading).at("vision_can_takeover"));
    mobile.reading.body.joints->at(12) += .07;
    assert(!mobile.c.status(mobile.t, &mobile.reading).at("vision_can_takeover"));
}

void run(const Choice &from, const Choice &to, bool was_headset, bool headset, bool isolated, bool report = false) {
    ManualRig r(from.name);
    r.gait.allow_transition = r.gait.allow_low_transition = true;
    r.gait.state.odometry = r.gait.state.still = true;
    if (isolated)
        r.reading.finger_data[1]->reserve[1][1] = 1;
    auto command = [&](const char *verb) {
        std::string reason;
        const bool ok = r.c.headset_command(verb, r.c.epoch(), r.fields().at("sample"), r.t,
                                            r.device, &r.reading, &reason);
        if (!ok)
            std::cerr << verb << " from " << from.name << " rejected: " << reason << std::endl;
        assert(ok);
    };
    settle(r, from, false);
    if (was_headset) {
        pose(r);
        command(from.verb);
        settle(r, from, true);
    }
    const auto previous = r.fields();
    if (headset) {
        if (!was_headset) {
            assert(r.c.status(r.t).at("vision_can_takeover"));
            pose(r);
        }
        command(to.verb);
    } else {
        if (was_headset)
            assert(r.status().at("can_takeover_vision"));
        Json fields{{"mode", to.name}, {"direct", true}};
        if (was_headset)
            fields["takeover"] = true;
        const std::string target = to.name;
        if (target == "full" || (target == "upper" && r.gait.state.low))
            fields["supported"] = true;
        if (r.gait.state.low && (target == "mobile" || target == "sport")) {
            fields["supported"] = true;
            fields["grounded"] = true;
        }
        const auto reply = r.request("manual_mode", fields);
        if (reply.first != 200)
            std::cerr << from.name << " to " << to.name << ": " << reply.second << std::endl;
        assert(reply.first == 200);
    }
    assert(previous.at("epoch") != r.c.epoch());
    assert(r.request("manual_keepalive", previous).first == 409);
    assert(!r.c.headset_command(from.verb, previous.at("epoch"), previous.at("sample"), r.t, r.device, &r.reading));
    settle(r, to, headset);
    if (report)
        std::cout << r.status() << '\n';
    const auto end_epoch = r.c.epoch();
    if (headset) {
        assert(r.request("manual_mode", {{"mode","off"}}).first == 409);
        command("CMD_OFF");
    } else {
        pose(r);
        assert(!r.c.headset_command("CMD_OFF", end_epoch, r.fields().at("sample"), r.t, r.device, &r.reading));
        assert(r.request("manual_mode", {{"mode", "off"}}).first == 200);
    }
    for (int i = 0; i < 135; ++i)
        r.tick();
    const auto idle = r.status();
    assert(idle.at("mode") == "off" && idle.at("authority") == "vision" && !idle.at("switching"));
    assert(r.c.epoch() != end_epoch && !r.gait.moves && !r.gait.jogs && !r.c.following());
}
} // namespace
#endif
int main(int argc, char **argv) {
#ifndef G1_WITH_DDS
    if (argc == 2 && std::string(argv[1]) == "--manual-ndjson") {
        for (auto to : modes)
            for (bool headset : {false, true})
                run(modes[0], to, false, headset, false, true);
        return 0;
    }
    lower_continuity();
    for (auto from : modes)
        for (auto to : modes)
            for (bool was_headset : {false, true})
                for (bool headset : {false, true})
                    for (bool isolated : {false, true})
                        run(from, to, was_headset, headset, isolated);
    std::cout << "128 mode/owner/hand combinations and exits passed.\n";
#endif
}
