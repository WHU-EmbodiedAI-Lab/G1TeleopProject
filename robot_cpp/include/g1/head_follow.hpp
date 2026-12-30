#pragma once
#include "g1/gait.hpp"
#include "g1/motion.hpp"
#include <algorithm>
#include <array>
#include <cmath>

namespace g1 {
// A command is valid for this CAMERA_MOVE only. The caller owns the gait lease
// and must stop its current jog on zero input, invalidation or loss of authority.
class HeadFollow {
  public:
    struct Command {
        bool valid = false;
        int forward = 0, left = 0, turn = 0;
        double speed_m_s = Gait::min_speed_m_s, turn_deg_s = Gait::min_turn_deg_s;
        bool moving() const { return valid && (forward || left || turn); }
    };

    // Only an explicit operator action may arm. The first post-arm frame sets
    // the baseline, so reconnects and changes of origin never produce a jog.
    void arm(double now) {
        *this = HeadFollow{};
        enabled_ = std::isfinite(now);
        last_received_ = checked_ = now;
    }
    void disarm() { enabled_ = false; }
    bool enabled() const { return enabled_; }

    // Run even in the absence of input. Both times are PC2 monotonic seconds.
    bool watchdog(double now) {
        if (!std::isfinite(now) || now < checked_ || now - last_received_ >= .15)
            disarm();
        checked_ = now;
        return enabled_;
    }

    Command update(const nlohmann::json &event, double received, double now) {
        if (!watchdog(now) || !std::isfinite(received) || received < last_received_ || received > now ||
            (have_pose_ && received == last_received_) || !Motion::valid_event(event) ||
            event.at("etype") != "CAMERA_MOVE" || event.contains("return_epoch") ||
            event.contains("return_runtime") || !event.contains("key") || event.at("key") != "defaultCamera" ||
            !event.contains("ts") || !event.at("ts").is_number_integer())
            return invalidate();
        const double ms = event.at("ts").get<double>();
        const auto m = event.at("value").at("camera").at("matrix").get<Matrix>();
        // OpenXR column-major. Reject inverted/near-vertical views where
        // horizontal heading is ambiguous, even for a valid rigid transform.
        if (ms < 0 || ms > 9007199254740991. || m[5] < .5 || std::hypot(m[8], m[10]) < .5)
            return invalidate();
        Command result;
        result.valid = true;
        const double yaw = std::atan2(m[8], m[10]);
        if (!have_pose_) {
            first_ms_ = ms;
            first_received_ = received;
            have_pose_ = true;
        } else {
            // Client milliseconds are from a different clock. Compare elapsed
            // intervals only. Never let a backlog or clock jump renew the jog.
            const double dt = (ms - last_ms_) / 1000.;
            if (dt < .015 || dt >= .15 ||
                std::abs((ms - first_ms_) / 1000. - (received - first_received_)) > .10)
                return invalidate();

            // Same OpenXR -> robot basis as Motion: -Z forward, -X left, +Y up.
            const double dx = last_[14] - m[14], dy = last_[12] - m[12], dz = m[13] - last_[13];
            const double dyaw = std::remainder(yaw - last_yaw_, 360. * rad);
            double trace = 0;
            for (int col = 0; col < 3; ++col)
                for (int row = 0; row < 3; ++row)
                    trace += last_[4 * col + row] * m[4 * col + row];
            // Check the whole pose for tracking resets, including height, pitch
            // and roll. Only planar motion and yaw can drive the robot.
            const double max_angle = std::min(25., 2. + 240. * dt) * rad;
            if (std::hypot(dx, dy, dz) > std::min(.18, .01 + 2.2 * dt) ||
                std::abs(dyaw) > max_angle || (trace - 1.) * .5 < std::cos(max_angle))
                return invalidate();

            const double heading = last_yaw_ + dyaw * .5;
            const double c = std::cos(heading), s = std::sin(heading);
            const Delta step{c * dx + s * dy, c * dy - s * dx, dyaw / rad, dt};
            result = jog(step, prior_);
            prior_ = step;
        }
        last_received_ = received;
        last_ms_ = ms;
        last_yaw_ = yaw;
        last_ = m;
        return result;
    }

  private:
    using Matrix = std::array<double, 16>;
    struct Delta {
        double x = 0, y = 0, deg = 0, dt = 0;
        double distance() const { return std::hypot(x, y); }
        bool walking() const { return distance() >= std::max(.003, .07 * dt); }
        bool turning() const { return std::abs(deg) >= std::max(.45, 8. * dt); }
    };
    static constexpr double rad = 3.14159265358979323846 / 180.;
    bool enabled_ = false, have_pose_ = false;
    double checked_ = 0, first_received_ = 0, last_received_ = 0, first_ms_ = 0, last_ms_ = 0, last_yaw_ = 0;
    Matrix last_{};
    Delta prior_{};

    Command invalidate() {
        disarm();
        return {};
    }
    static int sign(double v) { return (v > 0) - (v < 0); }
    static Command jog(const Delta &a, const Delta &b) {
        Command out;
        out.valid = true;
        // Require two consecutive, consistent increments. No integrator or
        // residual offset: the first stationary sample drops that axis to zero.
        if (a.walking() && b.walking() && a.x * b.x + a.y * b.y > .7 * a.distance() * b.distance()) {
            const double x = a.x + b.x, y = a.y + b.y;
            // Quantize to the eight directions accepted by Gait::jog.
            const double threshold = .41421356237 * std::max(std::abs(x), std::abs(y));
            out.forward = std::abs(x) >= threshold ? sign(x) : 0;
            out.left = std::abs(y) >= threshold ? sign(y) : 0;
            out.speed_m_s = std::clamp(std::hypot(x, y) / (a.dt + b.dt), Gait::min_speed_m_s, .15);
        }
        if (a.turning() && b.turning() && sign(a.deg) == sign(b.deg)) {
            out.turn = sign(a.deg);
            out.turn_deg_s = std::clamp(std::abs(a.deg + b.deg) / (a.dt + b.dt), Gait::min_turn_deg_s, 17.);
        }
        return out;
    }
};
} // namespace g1
