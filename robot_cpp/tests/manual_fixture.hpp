#pragma once
#include "g1/device.hpp"
#include <cassert>

#ifndef G1_WITH_DDS
namespace g1 {
// No transport, threads or system calls. Feed the real controller a stationary
// supported posture and echo each published command as its next measurement.
struct ManualRig {
    struct TestGait : Gait {
        GaitState state;
        int stops = 0, moves = 0, jogs = 0, renewals = 0;
        int transitions = 0;
        bool allow_transition = false, allow_low_transition = false;
        bool transition(bool regular, int initial_fsm) override {
            ++transitions;
            if (regular ? (!allow_transition || initial_fsm != -1) : (!allow_low_transition || initial_fsm != 501))
                return false;
            state.switching = true;
            return true;
        }
        int forward = 0, left = 0, turn = 0;
        double distance = 0, lateral = 0, yaw = 0, speed = 0, turn_speed = 0;
        std::optional<double> budget;
        GaitState status() override { return state; }
        void stop() override {
            ++stops;
            state.moving = state.jogging = false;
            state.still = true;
            forward = left = turn = 0;
        }
        void renew() override { ++renewals; }
        bool move(double d, double a, double y, double v, double w, std::optional<double> limit) override {
            if (!state.ready || state.moving || !valid_speed(v, w))
                return false;
            ++moves;
            distance = d;
            yaw = a;
            lateral = y;
            speed = v;
            turn_speed = w;
            budget = limit;
            state.travel_m = 0;
            state.still = state.jogging = false;
            state.moving = true;
            return true;
        }
        bool jog(int x, int y, int z, bool start, double v, double w) override {
            if (!state.ready || !valid_speed(v, w) || (start ? state.moving : !state.jogging))
                return false;
            ++jogs;
            forward = x;
            left = y;
            turn = z;
            speed = v;
            turn_speed = w;
            state.still = false;
            state.moving = state.jogging = true;
            return true;
        }
    } gait;
    struct TestDevice : Device {
        TestGait &backend;
        bool arms_only = false, all_joints = false;
        int disarms = 0;
        bool disarm_low() override { ++disarms; return backend.allow_transition; }
        explicit TestDevice(TestGait &g) : backend(g) {}
        Gait *gait() override { return &backend; }
        std::optional<Reading> poll() override { return std::nullopt; }
        bool prepare(const std::function<bool()> &) override { return false; }
        bool activate() override { return all_joints = true; }
        bool activate_arms_only() override { return arms_only = true; }
        bool write(Output &, WriteTrace &) override { return false; }
        // Exercise the hardware-only authorization gates with in-memory data.
        bool simulation() const override { return false; }
    } device{gait};
    double t = 100;
    Control c{false, t, 41, 71, true, true};
    Reading reading;
    Output last;
    Hands pose_hands{};
    const std::string client = std::string(32, 'a');
    explicit ManualRig(const std::string &mode, bool low = false) {
        auto &g = gait.state;
        g.known = true;
        g.low = low || mode == "full";
        g.ai = g.odometry = g.still = g.sdk_authority = g.ready = !g.low;
        g.fsm = g.low ? -1 : 501;
        reading.body.joints.emplace();
        (*reading.body.joints)[3] = .2;
        (*reading.body.joints)[12] = .03;
        reading.body.rpy.emplace();
        reading.joint_data.emplace();
        for (auto &hand : reading.finger_data)
            for (auto &r : hand.emplace().reserve)
                r[0] = 0x47314631u;
        for (int i = 0; i < 8; ++i)
            tick();
        const auto begin = request("manual_mode", {{"mode", mode}, {"supported", true}});
        assert(begin.first == 200);
        // SDK takeover takes one second. Its lease lasts only .85 s.
        for (int i = 0; i < (g.low ? 2 : 37); ++i) {
            tick();
            if (i % 12 == 10)
                assert(request("manual_keepalive").first == 200);
        }
        assert(status().at("mode") == mode);
    }
    bool tick(double dt = .03) {
        t += dt;
        reading.body.stamp = t;
        reading.hand_stamp.fill(t);
        c.hand_feedback(reading.fingers, t);
        c.manual_watchdog(t, device, &reading);
        return c.step(reading.body, t, [&](Output &o) {
            last = o;
            reading.body.q = o.q;
            auto &joints = *reading.body.joints;
            std::copy(o.q.begin(), o.q.end(), joints.begin() + 15);
            if (o.lower)
                std::copy(o.lower->begin(), o.lower->end(), joints.begin());
            if (o.hands)
                reading.fingers = *o.hands;
            return true;
        });
    }
    Json fields() {
        auto state = c.status(t);
        return {{"client", client}, {"runtime_id", state.at("runtime_id")},
                {"epoch", state.at("epoch")}, {"sample", state.at("sample")}};
    }
    Reply request(const std::string &action, Json extra = Json::object()) {
        if (action != "manual_status" && action != "manual_stop" && action != "manual_estop") {
            auto body = fields();
            body.update(extra);
            extra = std::move(body);
        }
        return c.manual(action, extra, t, device, &reading, pose_hands);
    }
    Json status() { return request("manual_status").second; }
};
} // namespace g1
#endif
