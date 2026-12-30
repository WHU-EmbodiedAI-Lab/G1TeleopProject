#pragma once
#include <algorithm>
#include <cmath>
#include <memory>
#include <optional>
#include <string>

namespace g1 {
namespace gait_detail {
// The SDK accepts float. Do not round any velocity component away from zero.
inline float sdk_velocity(double value) {
    const float rounded = static_cast<float>(value);
    return std::abs(rounded) > std::abs(value) ? std::nextafter(rounded, 0.f) : rounded;
}

// One budget per relative move. Never replenish it on direction changes,
// transition to turning, or a keepalive. Reject a whole pulse rather than
// relying on the controller to preempt the last velocity RPC in time.
class TravelLimit {
  public:
    static bool accepts(double forward, double lateral, double yaw_deg, std::optional<double> cap) {
        const double limit = cap.value_or(1.);
        return limit > 0 && limit <= 1 && std::hypot(forward, lateral) <= limit &&
               std::abs(yaw_deg) <= 90 && (forward != 0 || lateral != 0 || yaw_deg != 0);
    }
    TravelLimit(std::optional<double> cap = {}, double x = 0, double y = 0)
        : cap_(cap), x_(x), y_(y), stopped_((cap && !(*cap > 0 && *cap <= 1)) ||
                                            !std::isfinite(x) || !std::isfinite(y)) {}
    double travel_m() const { return travel_; }
    bool observe(double x, double y) {
        if (stopped_)
            return false;
        const double next = travel_ + std::hypot(x - x_, y - y_);
        if (!std::isfinite(next))
            return stop();
        x_ = x;
        y_ = y;
        travel_ = next;
        if (cap_ && travel_ >= *cap_)
            return stop();
        return true;
    }

    bool allow_pulse(double now, double odom_age, double speed, double ceiling, double pulse, double rpc) {
        if (stopped_ || !cap_)
            return !stopped_;
        if (!std::isfinite(now) || now < last_ || !(odom_age >= 0 && std::isfinite(odom_age)) ||
            !(speed >= 0 && speed <= ceiling && std::isfinite(ceiling)) ||
            !(pulse > 0 && rpc >= 0 && std::isfinite(pulse + rpc)))
            return stop();
        // Keep an independent command integral in case fresh odometry
        // repeatedly reports a frozen position. Overlapping pulses replace
        // one another. Reserve travel during odometry and RPC latency only
        // if the previous command could move the base.
        commanded_ += previous_speed_ * std::min(now - last_, lifetime_);
        const double in_flight = previous_speed_ * std::clamp(lifetime_ - (now - last_), 0., rpc);
        const double unseen = previous_speed_ > 0 ? ceiling * odom_age : 0.;
        const double expected = std::max(commanded_, travel_ + unseen) + in_flight;
        if (speed > 0 && expected + speed * pulse > *cap_)
            return stop();
        last_ = now;
        lifetime_ = pulse + rpc;
        previous_speed_ = speed;
        return true;
    }

  private:
    bool stop() {
        stopped_ = true;
        return false;
    }
    std::optional<double> cap_;
    double x_, y_, travel_ = 0;
    double last_ = 0, lifetime_ = 0, previous_speed_ = 0, commanded_ = 0;
    bool stopped_;
};
} // namespace gait_detail

struct GaitState {
    // A confirmed regular controller can still own the upper body when
    // the odometer has a gap. This never enables locomotion by itself.
    bool sdk_authority = false;
    bool known = false, low = false, ready = false, moving = false, switching = false;
    bool ai = false, still = false, odometry = false, handoff_done = false, jogging = false;
    int fsm = -1;
    double remaining_m = 0, remaining_lateral_m = 0, remaining_deg = 0;
    double x_m = 0, y_m = 0, yaw_deg = 0; // Odometry frame, valid only if odometry is true.
    std::string reason;
    double travel_m = 0; // Planar path length since the last relative move began.
};

// Runtime serializes these calls. Only the private worker may wait on a vendor RPC.
class Gait {
  public:
    static constexpr double min_speed_m_s = .06, max_speed_m_s = .30;
    static constexpr double min_turn_deg_s = 7., max_turn_deg_s = 35.;
    static constexpr bool valid_speed(double speed_m_s, double turn_deg_s) {
        return speed_m_s >= min_speed_m_s && speed_m_s <= max_speed_m_s &&
               turn_deg_s >= min_turn_deg_s && turn_deg_s <= max_turn_deg_s;
    }
#ifdef G1_WITH_DDS
    Gait();
    ~Gait();
    GaitState status();
    // Translate in the starting body frame (+x forward, +y left), then turn.
    // With a travel limit, stop on cumulative path length, including drift during turns.
    bool move(double distance_m, double yaw_deg, double lateral_m = 0,
              double speed_m_s = .15, double turn_deg_s = 17,
              std::optional<double> max_travel_m = std::nullopt);
    // A new press requires start=true. Only live jog updates extend the input lease.
    bool jog(int forward, int left, int turn, bool start,
             double speed_m_s = .15, double turn_deg_s = 17);
    void renew();
    void stop();
    // A direct transition only runs while the controller renews this specific job.
    bool transition(bool regular, int initial_fsm);
    // Keep motion feedback distinct from the level check needed for balance.
    void renew_transition(bool stationary, bool level);
    // Service handoff only. The caller must first revoke both command writers
    // and obtain confirmation that the robot is independently supported.
    bool restore();
    bool release();

  private:
    struct Worker;
    std::unique_ptr<Worker> worker_;
#else
    // Offline control tests can supply simulated observations and capture commands.
    virtual ~Gait() = default;
    virtual GaitState status() { return {}; }
    virtual bool move(double, double, double = 0, double = .15, double = 17,
                      std::optional<double> = std::nullopt) { return false; }
    virtual bool jog(int, int, int, bool, double = .15, double = 17) { return false; }
    virtual void renew() {}
    virtual void stop() {}
    virtual bool transition(bool, int) { return false; }
    virtual void renew_transition(bool, bool) {}
    virtual bool restore() { return false; }
    virtual bool release() { return false; }
#endif
};
} // namespace g1
