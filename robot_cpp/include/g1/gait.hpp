#pragma once
#include <memory>
#include <string>

namespace g1 {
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
    bool move(double distance_m, double yaw_deg, double lateral_m = 0,
              double speed_m_s = .15, double turn_deg_s = 17);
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
    // Release the factory ai service only when it is idle in zero-torque (FSM 0)
    // or damp (FSM 1), never from locked stand or walking gait.
    bool release_standby();

  private:
    struct Worker;
    std::unique_ptr<Worker> worker_;
#else
    GaitState status() { return {}; }
    bool move(double, double, double = 0, double = .15, double = 17) { return false; }
    bool jog(int, int, int, bool, double = .15, double = 17) { return false; }
    void renew() {}
    void stop() {}
    bool transition(bool, int) { return false; }
    void renew_transition(bool, bool) {}
    bool restore() { return false; }
    bool release() { return false; }
    bool release_standby() { return false; }
#endif
};
} // namespace g1
