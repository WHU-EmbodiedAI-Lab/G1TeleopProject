#pragma once
#include <nlohmann/json.hpp>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <deque>
#include <functional>
#include <optional>
#include <string>
#include <utility>

namespace g1 {
using Json = nlohmann::json;
using Reply = std::pair<int, Json>;
using Id = std::uint64_t;
using Arm = std::array<double, 14>;
using Fingers = std::array<double, 6>;
using Hands = std::array<Fingers, 2>;
struct ModelPoint {
    Arm q{};
    std::optional<Hands> hands;
};
using ModelPlan = std::array<ModelPoint, 16>;
struct Frame {
    double stamp = 0; // DDS source time converted to the host monotonic clock
    Arm q{}, dq{};
    std::optional<std::array<double, 29>> joints;
    std::optional<std::array<double, 3>> rpy;
    std::optional<double> battery;
};
struct Output {
    Id epoch = 0;
    Arm q{}, effort{};
    std::string source;
    std::optional<std::array<Fingers, 2>> hands;
    double gravity_scale = 0;
    double valid_until = INFINITY; // Bound to the original observation, including repeat writes.
    Id api_sample = 0; // A repeat may not outlive a target replacement in the same epoch.
};
struct Publication {
    enum Result { sent, skipped, failed } result;
    Publication(bool success) : result(success ? sent : failed) {}
    Publication(Result value) : result(value) {}
};
using Writer = std::function<Publication(Output &)>;
constexpr Id max_id = (Id(1) << 53) - 1;
// N1.7 validation and the API lease have separate deadlines. A trajectory
// must still be live on arrival and must stop moving before the lease expires.
constexpr double api_sample_ttl = .2;
constexpr double api_target_ttl = .25;
constexpr double n17_sample_ttl = 2.5;
constexpr double n17_target_ttl = 3.0;
constexpr double n17_step_seconds = .05;
constexpr double n17_plan_horizon = 16 * n17_step_seconds;
constexpr double n17_playback_limit = 1.2;
// N1.7 plans whole grasps, so its first step may start farther from the
// current pose than an interactive VLA step. The 0.35 rad/s writer bound
// still limits the actual motion on every cycle.
constexpr double n17_first_step_rad = .40;
// Both arms must settle before control can change hands.
constexpr double hold_error_limit = .06;
constexpr double hold_speed_limit = .15;
// One-shot smooth positioning: a single API move target may sit far from the
// current pose; the writer's 0.35 rad/s bound still limits the motion.
constexpr double move_ttl = 15.0;
bool valid_arm(const Arm &);
// Produce the exact float positions sent to the G1 driver, or reject the entire command.
std::optional<Arm> bounded_arm_command(const Arm &measured, const Arm &target, const Arm &effort);
double distance(const Arm &, const Arm &);
bool fresh(double now, double timestamp, double ttl);
double monotonic();

// Owned by the runtime. Calls, including the nonblocking publication callback,
// are serialized under one lock. IK, decoding and inference are outside it.
class Control {
  public:
    explicit Control(bool simulation, double now, Id epoch = 0, Id instance = 0, bool independent = true,
                     bool mac_stop_only = true);
    Json status(double now);
    Reply handle(const std::string &role, const std::string &action, const Json &body, double now,
                 double sample_fresh = api_sample_ttl, double target_fresh = api_target_ttl,
                 double offset_limit = .12);
    Reply model(const Json &v1, double stamp, const std::optional<std::array<Fingers, 2>> &hands, double now);
    Reply model_plan(const Json &ids, double stamp, const ModelPlan &plan,
                     const std::optional<Hands> &measured, double now);
    Reply preset(const Json &body, const std::optional<Hands> &measured, double now);
    // Runtime verifies freshness at acquisition and on every fast writer tick.
    void hand_feedback(const std::optional<Hands> &measured, double now);
    void pulse(double stamp, bool tracked, double now, bool missing = false);
    void return_head(Id instance, Id epoch, Id timestamp_ms, bool tracked, double received, double now);
    void replace_tracking(double now);
    bool command(const std::string &verb, Id epoch, Id sample, double now, bool recording = false);
    bool leave_standby(Id epoch, double now);
    // A Mac console may request the same one-time controller activation that
    // the headset normally performs. The solver thread consumes the request;
    // it never moves the arms by itself.
    bool request_activation(double now);
    bool mac_activation_pending() const { return activation_requested_; }
    bool activate(Id epoch, double now, const std::function<bool()> &start);
    bool started() const { return activated_; }
    bool ready_for_io() const { return runtime_ready_; }
    void fault(const std::string &, double now, bool fatal = false);
    bool vision(Id epoch, const Output &, double stamp, double now);
    bool step(const Frame &, double now, const Writer &emit = {});
    void expire(double now);
    void allow_restart() {
        if (!left_standby_ && !simulation_)
            restart_window_ = true;
    }
    void restart_failed(double now);
    bool restarting() const { return restart_; }
    void boot_home(std::optional<Arm> home, bool custom = false);
    std::optional<Arm> capture_pose(Id epoch, Id sample, double now);
    std::optional<Arm> home() const { return home_; }
    Id epoch() const { return epoch_; }
    bool following() const { return following_; }
    bool returning() const { return path_.has_value(); }
    void on_revoke(std::function<void()> f) { revoke_ = std::move(f); }
    bool permits(const Output &command, double now);

  private:
    struct Sample {
        Id id;
        double stamp;
        Arm q;
        bool held = false;
        bool steady = false;
    };
    struct Path {
        Arm origin, goal;
        double duration, support, elapsed = 0, settled = -INFINITY;
        bool settling = true;
        Id head_ms = 0;
        double clock_offset = INFINITY;
    };
    struct Playback {
        ModelPlan plan;
        ModelPoint entry;
        double stamp, begin, end;
    };
    struct Preset {
        std::string name;
        ModelPoint entry;
        double duration, settled = -INFINITY;
    };
    const bool stop_only_, independent_, simulation_;
    bool fatal_ = false, following_ = false, lost_ = false, need_pair_ = false;
    bool runtime_ready_ = false, activated_ = false, ever_ = false, restart_ = false;
    bool left_standby_ = false, restart_window_ = false, capture_home_ = true;
    bool activation_requested_ = false;
    bool move_target_ = false;
    bool model_reset_pending_ = false;
    bool custom_home_ = false;
    Id captured_sample_ = 0;
    std::string mode_ = "hold", reason_ = "startup", operator_, source_;
    Id epoch_, runtime_, sample_ = 0, seq_ = 0, used_sample_ = 0;
    double since_, mac_ = -INFINITY, xr_ = -INFINITY, last_ = -INFINITY, target_time_ = -INFINITY;
    double target_ttl_ = api_target_ttl;
    double used_ = -INFINITY, recovery_ = -INFINITY, invalid_ = -INFINITY, wait_ = -INFINITY;
    double steady_ = -INFINITY, blend_ = 0;
    double interrupted_support_ = 0;
    // Per-pose gravity is computed by Runtime. Only carry the fraction of
    // support actually published, never an expired target or its torques.
    double published_support_ = 0;
    bool api_support_ = false;
    unsigned return_head_frames_ = 0;
    unsigned count_ = 0;
    std::optional<Frame> frame_;
    Arm reference_{}, sent_{}, hold_effort_{};
    std::optional<Arm> hold_, home_;
    std::optional<Output> target_, confirmed_write_;
    std::optional<Playback> playback_;
    std::optional<Preset> preset_;
    std::optional<Hands> measured_hands_, sent_hands_;
    double hand_feedback_at_ = -INFINITY;
    std::optional<Path> path_;
    std::deque<Sample> history_;
    std::function<void()> revoke_;
    void change(const std::string &mode, const std::string &reason, double now, bool following = false);
    void stop(const std::string &, double);
    const char *return_interruption_ = nullptr;
    void interrupt_return(double, const char *cause);
    void freeze(double);
    bool ready(double now) const { return frame_ && fresh(now, frame_->stamp, .15); }
    bool active(double now) const { return fresh(now, last_, .15); }
    bool held(double) const;
    bool emergency() const;
    bool can_capture(double) const;
    bool api_available(double) const;
    bool can_resume(double) const;
    bool can_restart(double) const;
    bool reserve(double);
    bool can_home(double) const;
    double duration() const;
    std::string return_state() const;
    Output output(double);
    bool reset_confirmed(double now) const;
    void interpolate(Output &, double now, double dt);
};
} // namespace g1
