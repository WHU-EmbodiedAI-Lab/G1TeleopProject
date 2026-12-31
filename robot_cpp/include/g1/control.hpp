#pragma once
#include "g1/head_follow.hpp"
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
class Device;
struct DeepSeekAction;
class Gait;
struct GaitState;
struct Reading;
using Json = nlohmann::json;
using Reply = std::pair<int, Json>;
using Id = std::uint64_t;
using Arm = std::array<double, 14>;
using Waist = std::array<double, 3>;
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
    std::optional<std::array<double, 15>> lower{};
    bool arm_sdk = false;
    double arm_weight = 0;
    // Only the three SDK waist slots, never a low-level leg command.
    std::optional<Waist> waist{};
    // Bits 0..5 left, 6..11 right. A masked motor receives a stop, never q.
    std::uint16_t finger_stops = 0;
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
constexpr double manual_lease = .85;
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
// Interpolate the headset startup pose without rounding past either endpoint.
Arm vision_ramp(const Arm &anchor, const Arm &goal, double weight);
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
    Json status(double now, const Reading *latest = nullptr);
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
    bool ready_for_io() const { return runtime_ready_ || manual_following(); }
    void fault(const std::string &, double now, bool fatal = false);
    bool vision(Id epoch, const Output &, double stamp, double now);
    bool step(const Frame &, double now, const Writer &emit = {});
    void expire(double now);
    void allow_restart() {
        managed_restart_ = !simulation_;
        if (!left_standby_ && !simulation_)
            restart_window_ = true;
    }
    bool service_restart_available() const { return managed_restart_ && !restart_; }
    bool request_service_restart(bool headset, double now);
    void restart_failed(double now);
    bool restarting() const { return restart_; }
    void boot_home(std::optional<Arm> home, bool custom = false);
    std::optional<Arm> capture_pose(Id epoch, Id sample, double now);
    std::optional<Arm> home() const { return home_; }
    Id epoch() const { return epoch_; }
    bool following() const { return following_ || manual_following(); }
    bool manual_following() const { return manual_ && manual_->vision; }
    bool tracking_authority() const { return following() || returning() || (manual_ && manual_->headset_owner); }
    Id vision_revision() const { return vision_revision_; }
    // Called under the runtime lock by the paired headset transport only.
    bool headset_command(const std::string &, Id epoch, Id sample, double now, Device &, const Reading *,
                         std::string *issue = nullptr);
    bool headset_frame(const Json &, double received, double now);
    void allow_deepseek(bool enabled) { deepseek_enabled_ = enabled; }
    void finish_deepseek(Id epoch, Id sample, const DeepSeekAction &, double now, const Reading *);
    bool returning() const { return path_.has_value(); }
    void on_revoke(std::function<void()> f) { revoke_ = std::move(f); }
    void on_manual_hold(std::function<void()> f) { manual_hold_ = std::move(f); }
    bool permits(const Output &command, double now);
    Reply manual(const std::string &action, const Json &body, double now, Device &, const Reading *,
                 const std::optional<Hands> &pose_hands = std::nullopt, bool headset = false);
    void manual_watchdog(double now, Device &, const Reading *);
    void shutdown_manual(double now, const Writer &emit);

  private:
    struct Manual {
        std::string mode, client;
        std::array<double, 41> goal{}, cursor{};
        double refreshed = 0, weight = 0;
        Id written = 0, heartbeat = 0;
        // Each physical press has its own generation. Neither an arm command
        // nor an ordinary heartbeat can refresh or reopen a released press.
        Id jog_id = 0, jog_sample = 0;
        bool jog_open = false;
        bool sdk = false, fingers = false, releasing = false;
        // Keep the gait controller's original pose across SDK owner changes.
        std::optional<Arm> gait_arms;
        struct Handover {
            Arm origin{}, target{};
            double duration = 0, elapsed = 0, settled = 0, fade = 0, weight = 0;
            double stalled = 0;
            bool blending = false;
        };
        std::optional<Handover> handover;
        // Align once per axis between deliberate movements. The measured
        // target is frozen on request, never updated by subsequent sag.
        struct Alignment {
            std::array<double, 29> origin{}, target{};
            int first = 15;
            double elapsed = 0;
            bool started = false;
        };
        std::array<bool, 29> aligned{};
        std::optional<Alignment> alignment;
        Id aligned_at = 0;
        bool cancelled_alignment = false;
        // Preserve only an existing full-body writer's fixed leg/waist
        // command while upper is read-only or a gait handoff is pending.
        bool lower_hold = false;
        bool handoff_active() const { return alignment.has_value(); }
        // Upper-body streams use the operator's existing writer. An SDK
        // locomotion-only mode must never acquire the arms implicitly.
        bool upper_mode() const { return mode == "upper" || mode == "mobile" || mode == "full"; }
        bool locomotion() const { return mode == "mobile" || mode == "sport"; }
        bool vision = false, head_follow = false, head_jog = false, headset_owner = false;
        HeadFollow head;
        double vision_since = -INFINITY, vision_target = -INFINITY;
        Id vision_barrier = 0, arm_sequence = 0, base_barrier = 0, camera_ms = 0;
        double camera_offset = INFINITY;
        double arm_deadline = -INFINITY;
        // One user request can consume exactly one bounded move.
        std::string ai_state = "idle";
        double ai_limit = 0, ai_speed = 0, ai_turn = 0, ai_deadline = 0;
        Id ai_sample = 0;
        bool ai_busy() const { return ai_state == "pending" || ai_state == "moving"; }
        // Model plans never renew the operator's lease.
        bool vla = false, three_views = false, positioning = false, positioned = false;
        Id vla_revision = 0, vla_grant_sample = 0, motion_sample = 0;
        Id transfer_barrier() const {
            return std::max({written, vision_barrier, base_barrier, jog_sample, vla_revision, motion_sample});
        }
        bool holding_fingers = false;
        double vla_since = -INFINITY, vla_deadline = -INFINITY;
        double settled_since = -INFINITY;
        // Per-session isolation of fingers that did not follow a reset.
        // Only a new explicit reset or joint adjustment retries that axis.
        bool resetting_hands = false, pose_warning = false;
        std::array<bool, 12> skipped{};
        std::array<double, 12> hand_error{}, hand_progress_at{};
        double arm_finished_at = -INFINITY;
        std::optional<Waist> waist;
        double gait_pause = -INFINITY;
        bool entering = false, submitted = false, settling_hold = false;
        int initial_fsm = -1; // -1 identifies a verified low-level source.
        double deadline = 0;
    };
    std::optional<Manual> manual_;
    bool deepseek_enabled_ = false;
    Id vision_revision_ = 0;
    double camera_stamp_ = -INFINITY;
    const char *headset_blocker(double, const GaitState &) const;
    bool headset_available(double) const;
    void stop_head();
    void pause_headset();
    void check_tracking(double now, const Reading *);
    bool apply_headset(const Output &, double stamp, double now);
    // Sticky across retakes and changes of manual mode. A faulty encoder is
    // not a safe hold target, even for an already queued command.
    std::uint16_t finger_faults_ = 0;
    // Unlike the sticky fault mask, bridge confirmation expires on every loss of feedback.
    std::uint16_t bridge_stopped_ = 0;
    double bridge_stamp_ = -INFINITY;
    std::optional<double> finger_error_;
    bool finger_paused_vla_ = false;
    void isolate_fingers(std::uint16_t mask, std::optional<double> error);
    void advance_release(Manual &, double dt);
    bool prepare_alignment(Manual &, const Reading &, double now) const;
    void advance_alignment(Manual &, double dt);
    // Reclaim is explicit and must never double as emergency acknowledgement.
    bool emergency_latched_ = false;
    std::string last_manual_mode_;
    double retake_still_since_ = -INFINITY;
    Gait *gait_ = nullptr;
    bool release_sdk_ = false;
    const char *gait_issue_ = nullptr;
    const char *feedback_issue_ = nullptr;
    int feedback_joint_ = -1;
    double feedback_value_ = 0, feedback_limit_ = 0;
    Id manual_stop_sample_ = 0;
    bool paused_hold_ = false;
    std::string mode_progress(const GaitState &) const;
    bool manual_upper_ready(const GaitState &, double now) const;
    bool manual_sport_ready(const GaitState &, double now) const;
    bool manual_motion_idle() const;
    bool mode_transfer_ready(const GaitState &, double now, const Reading *latest) const;
    void abort_entry(double now, const std::string &reason);
    void cancel_upper_plan(bool hold = false);
    void leave_manual(double now, const char *reason);
    bool manual_step(double now, const Writer &emit);
    void advance_handoff(double now, Device &, const Reading *);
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
        bool settling = true, open_hands = false;
        Hands initial_hands{};
        double goal_support = 0;
        Id head_ms = 0;
        double clock_offset = INFINITY;
    };
    struct Playback {
        ModelPlan plan;
        ModelPoint entry;
        double stamp, begin, end;
    };
    void sample_playback(Output &, double t) const;
    struct Preset {
        std::string name;
        ModelPoint entry;
        double duration, settled = -INFINITY;
    };
    const bool stop_only_, independent_, simulation_;
    bool fatal_ = false, following_ = false, lost_ = false, need_pair_ = false;
    bool runtime_ready_ = false, activated_ = false, ever_ = false, restart_ = false;
    bool left_standby_ = false, restart_window_ = false, capture_home_ = true;
    bool managed_restart_ = false;
    bool activation_requested_ = false;
    bool move_target_ = false;
    bool model_reset_pending_ = false;
    bool model_pose_warning_ = false;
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
    std::function<void()> manual_hold_;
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
    bool can_return(double now, const Arm &goal, bool open_hands = false) const;
    double return_duration(const Arm &goal, bool open_hands) const;
    std::string return_state() const;
    Output output(double);
    bool reset_confirmed(double now) const;
    void finish_playback();
    void interpolate(Output &, double now, double dt);
};
} // namespace g1
