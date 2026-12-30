#include "g1/control.hpp"
#include "g1/gait.hpp"
#include "g1/manual_joints.hpp"
#include <chrono>
#include <random>
#include <map>
#include <set>

namespace g1 {
namespace {
constexpr double gap = 2. / 30.;
constexpr double api_arm_speed = .35;   // radians/s
constexpr double api_hand_speed = 1.;   // normalized travel/s
constexpr double open_tolerance = .06;  // including the measured ~.05 residual on resting fingers
// Driver order: pitch, roll, yaw, elbow, then three wrist axes on each side.
// G1-29 / Revo2. In torso coordinates the palm centers are near
// (0.318, +/-0.170, 0.094) m, with normals -Y/+Y and fingers forward.
// Keep shoulder/wrist pitch close to the observed Stage C first chunk.
// Shoulder and wrist yaw compensate the roll of the shoulder mount.
constexpr Arm model_pose{-.055, .145, -.015, -.090, -.140, .030, .055,
                         -.055, -.145, .015, -.090, .140, .030, -.055};
// Shoulder pitch and elbows from the measured G1 rest (observation/state.json).
// Widen roll for thumb/hip clearance and center wrists. Never change power.
constexpr Arm sides_pose{.175, .35, 0, 1.22, 0, 0, 0, .175, -.35, 0, 1.22, 0, 0, 0};
bool valid_hands(const Hands &hands) {
    for (const auto &hand : hands)
        for (double value : hand)
            if (!(value >= 0 && value <= 1))
                return false;
    return true;
}
double closure(const Hands &hands) {
    double value = 0;
    for (const auto &hand : hands)
        value = std::max(value, *std::max_element(hand.begin(), hand.end()));
    return value;
}
double smooth(double x) {
    x = std::clamp(x, 0., 1.);
    return x * x * (3 - 2 * x);
}
double mix(double from, double to, double weight) {
    return (1 - weight) * from + weight * to;
}
constexpr std::array<const char *, 14> arm_names = {
    "left_shoulder_pitch_joint", "left_shoulder_roll_joint", "left_shoulder_yaw_joint", "left_elbow_joint",
    "left_wrist_roll_joint", "left_wrist_pitch_joint", "left_wrist_yaw_joint",
    "right_shoulder_pitch_joint", "right_shoulder_roll_joint", "right_shoulder_yaw_joint", "right_elbow_joint",
    "right_wrist_roll_joint", "right_wrist_pitch_joint", "right_wrist_yaw_joint"};
// q and dq are in driver order (seven left, seven right), unlike Stage C.
struct Peak {
    double rad = 0;
    const char *joint = nullptr;
    void include(const Arm &a, const Arm &b) {
        for (size_t i = 0; i < a.size(); ++i) {
            const auto delta = std::abs(a[i] - b[i]);
            if (delta > rad) {
                rad = delta;
                joint = arm_names[i];
            }
        }
    }
    Json name() const { return joint ? Json(joint) : Json(nullptr); }
};
constexpr Arm arm_lower = {-3.0892, -1.5882, -2.618, -1.0472, -1.972222054, -1.614429558, -1.614429558,
                           -3.0892, -2.2515, -2.618, -1.0472, -1.972222054, -1.614429558, -1.614429558};
constexpr Arm arm_upper = {2.6704, 2.2515, 2.618, 2.0944, 1.972222054, 1.614429558, 1.614429558,
                           2.6704, 1.5882, 2.618, 2.0944, 1.972222054, 1.614429558, 1.614429558};
bool in_arm_range(size_t i, double q) { return arm_lower[i] <= q && q <= arm_upper[i]; }
Id random_id() {
    std::random_device r;
    return std::uniform_int_distribution<Id>(1, max_id)(r);
}
Id next(Id n) { return n % max_id + 1; }
bool positive(const Json &j) { return j.is_number_integer() && j > 0 && j <= max_id; }
template <class T> Json maybe(const std::optional<T> &t) { return t ? Json(*t) : Json(nullptr); }
double maxabs(const Arm &a) {
    double m = 0;
    for (double x : a) {
        if (!std::isfinite(x))
            return INFINITY;
        m = std::max(m, std::abs(x));
    }
    return m;
}
Reply error(int code, const char *what) { return {code, {{"error", what}}}; }
const std::map<std::string, std::set<std::string>> fields = {{"status", {}},
                                                             {"stop", {}},
                                                             {"resume", {"runtime_id", "epoch", "sample"}},
                                                             {"activate", {}},
                                                             {"move", {"epoch", "sample", "q"}},
                                                             {"supervise", {"epoch", "supervisor"}},
                                                             {"release", {"epoch", "supervisor"}},
                                                             {"heartbeat", {"supervisor"}},
                                                             {"reset", {"epoch", "supervisor"}},
                                                             {"restart", {"epoch", "supervisor"}},
                                                             {"mode", {"mode", "epoch", "supervisor"}},
                                                             {"target", {"epoch", "seq", "sample", "q"}}};
} // namespace
double monotonic() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
bool fresh(double t, double stamp, double ttl) { return t >= stamp && t - stamp < ttl; }
double distance(const Arm &a, const Arm &b) {
    double m = 0;
    for (size_t i = 0; i < 14; i++)
        m = std::max(m, std::abs(a[i] - b[i]));
    return m;
}
bool valid_arm(const Arm &q) {
    for (size_t i = 0; i < q.size(); i++)
        if (!in_arm_range(i, q[i]))
            return false;
    return true;
}
std::optional<Waist> valid_waist(const std::array<double, 29> &q) {
    Waist pose{};
    for (int k = 0; k < 3; ++k) {
        const int id = 12 + k;
        const double angle = manual_to_deg(id, q[id]);
        if (!(angle >= manual_joints[id].min_deg && angle <= manual_joints[id].max_deg))
            return std::nullopt;
        pose[k] = q[id];
    }
    return pose;
}
std::optional<Arm> bounded_arm_command(const Arm &measured, const Arm &target, const Arm &effort) {
    // The 250 Hz writer can see a newer feedback sample than the 30 Hz arbiter.
    if (!valid_arm(measured) || !valid_arm(target))
        return std::nullopt;
    // G1_29 joint effort limits in URDF order, Nm per side.
    constexpr std::array<double, 7> limit{25, 25, 25, 25, 25, 5, 5};
    for (size_t i = 0; i < effort.size(); ++i)
        if (!(std::abs(effort[i]) <= limit[i % limit.size()]))
            return std::nullopt;
    // Preserve the original uniform 30 rad/s per 4 ms clipping.
    const auto scale = std::max(1., distance(target, measured) / .12);
    Arm command{};
    for (size_t i = 0; i < command.size(); ++i) {
        const double q = scale == 1. ? target[i] : measured[i] + (target[i] - measured[i]) / scale;
        if (!in_arm_range(i, q))
            return std::nullopt;
        // Only correct outward float rounding of a legal double. Every G1 arm range contains zero.
        const float wire = static_cast<float>(q);
        command[i] = in_arm_range(i, wire) ? wire : std::nextafter(wire, 0.f);
    }
    // The serialized float, not only the original double, must lie inside each joint range.
    if (!valid_arm(command))
        return std::nullopt;
    return command;
}
Control::Control(bool sim, double t, Id epoch, Id instance, bool independent, bool mac_stop_only)
    : stop_only_(mac_stop_only), independent_(mac_stop_only || independent), simulation_(sim),
      epoch_(epoch ? epoch : random_id()),
      runtime_(instance ? instance : random_id()), since_(t) {
    if (independent_)
        mode_ = "vision";
}
void Control::boot_home(std::optional<Arm> h, bool custom) {
    capture_home_ = false;
    home_ = (h && valid_arm(*h)) ? h : std::nullopt;
    custom_home_ = custom && home_.has_value();
    // A tap issued before this replacement must never move to the new goal.
    if (custom_home_ && mode_ == "vision")
        history_.clear();
}
bool Control::emergency() const { return reason_ == "mac_stop" || reason_ == "vision_stop_emergency"; }
bool Control::held(double t) const {
    return ready(t) && active(t) && source_ == "hold" && hold_ && distance(sent_, *hold_) <= 1e-6 &&
           distance(frame_->q, *hold_) <= hold_error_limit && maxabs(frame_->dq) <= hold_speed_limit;
}
bool Control::api_available(double t) const {
    if (!runtime_ready_ || !active(t) || !ready(t) || fatal_ || restart_ || following_ || path_ || vision_sdk_)
        return false;
    if (mode_ == "api")
        return (stop_only_ || (!operator_.empty() && fresh(t, mac_, 1.2))) && (target_ || held(t));
    return stop_only_ && mode_ == "vision" && held(t) && !history_.empty() &&
           history_.back().id == sample_ && history_.back().held;
}
void Control::freeze(double t) {
    if (source_ != "vision")
        return;
    hold_effort_ = {};
    hold_ = ready(t) ? std::optional<Arm>(frame_->q) : std::nullopt;
    if (confirmed_write_ && hold_ && active(t) && runtime_ready_ &&
        distance(confirmed_write_->q, *hold_) <= hold_error_limit && maxabs(frame_->dq) <= .15) {
        hold_ = confirmed_write_->q;
        hold_effort_ = confirmed_write_->effort;
    }
}
void Control::release_vision_sdk(double t) {
    if (!vision_sdk_)
        return;
    release_sdk_ = vision_sdk_weight_ > 0;
    if (release_sdk_) {
        release_sdk_weight_ = vision_sdk_weight_;
        release_sdk_fade_ = 0;
        release_sdk_last_ = -INFINITY;
        release_sdk_waist_ = vision_sdk_waist_;
        release_sdk_has_q_ = frame_.has_value();
        if (frame_)
            release_sdk_q_ = active(t) && valid_arm(sent_) && distance(sent_, frame_->q) <= .108
                                 ? sent_ : frame_->q;
    }
    vision_sdk_ = false;
    vision_sdk_weight_ = 0;
    vision_sdk_progress_ = 0;
    vision_sdk_waist_.reset();
    runtime_ready_ = false;
    last_ = -INFINITY;
    published_support_ = 0;
}
void Control::change(const std::string &mode, const std::string &why, double t, bool following) {
    retake_still_since_ = -INFINITY;
    if (mode != "stopped")
        emergency_latched_ = false;
    if (manual_ && !manual_->entering)
        last_manual_mode_ = manual_->mode;
    else if (mode != "stopped" || reason_ != "gait_lost")
        last_manual_mode_.clear();
    if (mode == "manual" || (mode_ == "stopped" && mode != "stopped")) {
        feedback_issue_ = gait_issue_ = nullptr;
        feedback_joint_ = -1;
    }
    // Hand the last *published* support fraction to the headset's own ramp.
    // Normal API expiry/rejection retains support at the new measured pose.
    if (following && (api_support_ || (mode_ == "vision" && source_ == "hold" && active(t))))
        interrupted_support_ = published_support_;
    else if (!(following && reason_ == "vision_return_interrupted"))
        interrupted_support_ = 0;
    if (mode == "stopped" || following || why == "vision_return")
        api_support_ = false;
    const bool loss = mode_ == "vision" && mode == "vision" && following_ &&
                      (why == "tracking_lost" || why == "vision_timeout" || why == "stale_ik");
    const bool revoke = mode_ == "api" || mode_ == "vision" || mode_ == "manual" || mode == "stopped";
    if (manual_) {
        if (gait_)
            gait_->stop();
        release_sdk_ = manual_->sdk && mode != "manual";
        if (release_sdk_) {
            release_sdk_weight_ = manual_->weight;
            release_sdk_fade_ = 0;
            release_sdk_last_ = -INFINITY;
            release_sdk_waist_ = manual_->waist;
            release_sdk_has_q_ = frame_.has_value();
            if (frame_)
                release_sdk_q_ = active(t) && valid_arm(sent_) && distance(sent_, frame_->q) <= .108
                                     ? sent_ : frame_->q;
        }
        if (manual_->sdk) {
            last_ = -INFINITY;
            published_support_ = 0;
        }
        manual_.reset();
    }
    if (vision_sdk_ && mode != "vision")
        release_vision_sdk(t);
    if (mode != "manual")
        joint_warnings_.clear();
    if (mode == "stopped" && gait_)
        gait_->stop();
    if (loss)
        freeze(t);
    else {
        hold_effort_ = {};
        if (mode == "stopped" || source_ != "hold" || !hold_)
            hold_ = ready(t) ? std::optional<Arm>(frame_->q) : std::nullopt;
    }
    confirmed_write_.reset();
    epoch_ = next(epoch_);
    mode_ = mode;
    reason_ = why;
    since_ = t;
    following_ = following;
    target_.reset();
    playback_.reset();
    preset_.reset();
    sent_hands_.reset();
    target_ttl_ = api_target_ttl;
    move_target_ = false;
    path_.reset();
    if (mode == "stopped")
        activation_requested_ = false;
    need_pair_ = false;
    target_time_ = used_ = recovery_ = invalid_ = wait_ = -INFINITY;
    seq_ = used_sample_ = captured_sample_ = 0;
    history_.clear();
    if (mode == "api" && why == "mac_api" && frame_)
        history_.push_back({sample_, frame_->stamp, frame_->q});
    if (revoke) {
        source_.clear();
        try {
            if (revoke_)
                revoke_();
        } catch (...) {
            mode_ = "stopped";
            reason_ = "revoke_failed";
            api_support_ = false;
            interrupted_support_ = 0;
            fatal_ = true;
            following_ = false;
            hold_effort_ = {};
        }
    }
}
void Control::fault(const std::string &why, double t, bool fatal) {
    if (mode_ != "stopped")
        change("stopped", why, t);
    else if (stop_only_ && emergency() && why != "mac_stop" && why != "vision_stop_emergency") {
        // A fault during an emergency hold requires service, even if feedback later recovers.
        reason_ = why;
        epoch_ = next(epoch_);
        history_.clear();
    }
    if (fatal && !fatal_) {
        fatal_ = true;
        reason_ = why;
    }
}
void Control::stop(const std::string &why, double t) {
    if (why == "mac_stop" || why == "vision_stop_emergency")
        emergency_latched_ = true;
    if (mode_ == "stopped") {
        // Keep the first latched reason: a later Mac stop must not relabel a
        // headset emergency or an earlier driver/feedback fault.
        epoch_ = next(epoch_);
        history_.clear();
        since_ = t;
    } else
        fault(why, t);
}
void Control::interrupt_return(double t, const char *cause) {
    // Invalidate the trajectory, pending samples and writer lease immediately.
    // Hold measured joints. Recompute gravity there at the last published
    // fraction, without reusing a path target, hand pose or stale torque.
    const double support = path_->support;
    return_interruption_ = cause;
    change("vision", "vision_return_interrupted", t);
    if (mode_ == "vision")
        interrupted_support_ = support;
}
void Control::expire(double t) {
    if (!operator_.empty() && !fresh(t, mac_, 1.2)) {
        mac_ = -INFINITY;
        operator_.clear();
        if (!independent_ || mode_ == "api")
            stop("mac_timeout", t);
    }
    if (frame_ && !ready(t))
        fault("feedback_timeout", t);
    if (std::isfinite(last_) && !active(t))
        fault("writer_timeout", t);
    if (std::isfinite(xr_) && !fresh(t, xr_, .25)) {
        xr_ = -INFINITY;
        lost_ = true;
        if (mode_ == "vision")
            history_.clear();
    }
    if (path_) {
        if (!fresh(t, xr_, .25))
            interrupt_return(t, "tracking_timeout");
        else if (path_->open_hands && (!measured_hands_ || !fresh(t, hand_feedback_at_, .15)))
            interrupt_return(t, "hand_lost");
        else if (t - since_ >= path_->duration + 3) {
            if (path_->open_hands && !reset_confirmed(t))
                interrupt_return(t, "hand_unconfirmed");
            else
                fault("return_timeout", t);
        }
    } else if (following_ && !fresh(t, xr_, .25))
        change("vision", "tracking_lost", t);
    else if (following_ && target_ && !fresh(t, target_time_, .25)) {
        // Live tracking, but no usable IK sample. Hold without renewing a motion deadline.
        freeze(t);
        target_.reset();
        need_pair_ = true;
        invalid_ = t;
        recovery_ = -INFINITY;
        wait_ = t;
        reason_ = "tracking_wait";
    } else if (target_ && !fresh(t, target_time_, target_ttl_)) {
        // Expiring a position request stops chasing the target. With live
        // feedback, a missed preset is advisory, never an arrival or a lock.
        if (preset_ && preset_->name == "model" && mode_ == "api" && ready(t) &&
            measured_hands_ && fresh(t, hand_feedback_at_, .15)) {
            model_reset_pending_ = false;
            model_pose_warning_ = true;
            change(stop_only_ ? "vision" : "api", "api_pose_warning", t);
            return;
        }
        const bool hand_timeout = preset_ && target_->hands && !reset_confirmed(t);
        change(stop_only_ && mode_ == "api" ? "vision" : mode_,
               hand_timeout ? "hand_reset_timeout" : mode_ + "_timeout", t);
    } else if (mode_ == "api" && target_ && target_->hands && (preset_ || playback_) &&
               (!measured_hands_ || !fresh(t, hand_feedback_at_, .15))) {
        change(stop_only_ ? "vision" : "api", "hand_feedback_expired", t);
    }
    else if (std::isfinite(wait_) && !fresh(t, wait_, 3))
        change("vision", "ik_timeout", t);
}
bool Control::can_resume(double t) const {
    return stop_only_ && mode_ == "stopped" && emergency() && !fatal_ && !restart_ &&
           !manual_ && !release_sdk_ && (!gait_ || !gait_->status().switching) &&
           ready(t) && !history_.empty() && history_.back().id == sample_ &&
           ((!left_standby_ && !activated_ && !ever_) || (runtime_ready_ && held(t)));
}
bool Control::can_restart(double t) const {
    return restart_window_ && !restart_ && !left_standby_ && !activated_ && !vision_sdk_ && !ever_ && !fatal_ &&
           !runtime_ready_ && ready(t) && !following_ && mode_ != "api" && !path_ && !target_ &&
           ((independent_ && mode_ == "vision") || (!operator_.empty() && fresh(t, mac_, 1.2)));
}
bool Control::reserve(double t) {
    if (!can_restart(t))
        return false;
    stop("restart_pending", t);
    if (fatal_)
        return false;
    restart_ = true;
    restart_window_ = false;
    return true;
}
void Control::restart_failed(double t) {
    restart_ = false;
    fault("restart_marker_failed", t, true);
}
double Control::return_duration(const Arm &goal, bool open_hands) const {
    // Peak speed of the quintic is 1.875 times its mean. Reserve enough
    // time for even a fully closed hand to open after the settling phase.
    return std::max(open_hands ? 1.875 / api_hand_speed : 1.,
                    1.875 * distance(sent_, goal) / api_arm_speed);
}
bool Control::can_return(double t, const Arm &goal, bool open_hands) const {
    if (mode_ != "vision" || path_ || history_.empty() || !runtime_ready_ || !active(t) || !ready(t) ||
        (!independent_ && !fresh(t, mac_, 1.2)) || !fresh(t, xr_, .25) || return_duration(goal, open_hands) > 20 ||
        (open_hands && (!measured_hands_ || !fresh(t, hand_feedback_at_, .15))) ||
        (vision_sdk_ && (!gait_ || !gait_->status().sdk_authority || vision_sdk_weight_ < 1.)))
        return false;
    if (!following_)
        return held(t) && xr_ > since_;
    // A stale IK target must never be reused. A confirmed, stationary hold
    // with live tracking can still enter the separate return settling phase.
    return !need_pair_ && confirmed_write_ && distance(sent_, frame_->q) <= .04 &&
           ((source_ == "vision" && fresh(t, target_time_, gap)) || held(t));
}
bool Control::can_capture(double t) const {
    if (!following_ || mode_ != "vision" || !runtime_ready_ || !active(t) || !ready(t) ||
        path_ || need_pair_ || !fresh(t, xr_, .25) || !fresh(t, target_time_, gap) ||
        !std::isfinite(used_) || (!independent_ && !fresh(t, mac_, 1.2)) ||
        history_.empty() || history_.back().id != sample_)
        return false;
    // Verify measured motion over several consecutive samples. Never save the headset's IK target.
    double previous = frame_->stamp;
    for (auto it = history_.rbegin(); it != history_.rend(); ++it) {
        if (!it->steady || previous - it->stamp > .10 || distance(it->q, frame_->q) > .04)
            return false;
        if (frame_->stamp - it->stamp >= .12)
            return true;
        previous = it->stamp;
    }
    return false;
}
std::optional<Arm> Control::capture_pose(Id e, Id sample, double t) {
    expire(t);
    if (e != epoch_ || !sample || sample <= captured_sample_ || !can_capture(t))
        return std::nullopt;
    for (auto it = history_.rbegin(); it != history_.rend(); ++it) {
        if (!it->steady || !fresh(t, it->stamp, .7) || distance(it->q, frame_->q) > .04)
            break;
        if (it->id == sample) {
            captured_sample_ = sample_;
            return frame_->q;
        }
    }
    return std::nullopt;
}
std::string Control::return_state() const {
    if (path_)
        return path_->settling ? "settling" : "moving";
    if (reason_ == "vision_home")
        return "completed";
    if (reason_ == "return_timeout")
        return "timeout";
    if (reason_ == "vision_return_interrupted") {
        const std::string cause = return_interruption_ ? return_interruption_ : "";
        if (cause == "unsettled" || cause == "cancelled" || cause == "hand_unconfirmed" || cause == "hand_lost")
            return cause;
        return "interrupted";
    }
    return "idle";
}
Json Control::status(double t) {
    expire(t);
    bool ok = ready(t), online = fresh(t, mac_, 1.2), locked = mode_ == "stopped", confirmed = held(t);
    bool selectable = mode_ == "hold" && ok && online;
    const bool holding = ok && source_ == "hold" && hold_;
    Peak error, speed;
    if (holding) {
        error.include(frame_->q, *hold_);
        speed.include(frame_->dq, Arm{});
    }
    return {
        {"epoch", epoch_},
        {"sample", sample_},
        {"mode", mode_},
        {"manual_mode", manual_ && !manual_->entering ? manual_->mode : "off"},
        {"finger_fault_mask", finger_faults_},
        {"finger_fault_paused_vla", finger_paused_vla_},
        {"joint_warnings", warnings_json(t)},
        {"arm_sdk_weight", manual_ && manual_->sdk ? Json(manual_->weight) :
                           vision_sdk_ ? Json(vision_sdk_weight_) : Json(nullptr)},
        {"pending_mode", manual_ && manual_->entering ? Json(manual_->mode) : Json(nullptr)},
        {"reason", reason_},
        {"locked", locked},
        {"fatal", fatal_},
        {"mac_online", online},
        {"vision_online", fresh(t, xr_, .25) && (reason_ != "vision_return_interrupted" || xr_ > since_)},
        {"runtime_id", runtime_},
        {"restart_pending", restart_},
        {"can_restart", can_restart(t)},
        {"can_resume", can_resume(t)},
        {"mac_resume_supported", stop_only_ && !simulation_},
        {"mac_stop_only", stop_only_},
        {"supervision_required", !stop_only_},
        {"vision_independent", independent_},
        {"can_release_supervision",
         !operator_.empty() && mode_ == "hold" && !activated_ && (simulation_ || !ever_)},
        {"vision_following", following_},
        {"tracking_hold", mode_ == "vision" && (reason_ == "tracking_lost" || reason_ == "vision_timeout" ||
                                                reason_ == "stale_ik" || reason_ == "tracking_wait")},
        {"tracking_recovery", std::isfinite(recovery_) && !need_pair_},
        {"returning", bool(path_)},
        {"return_state", return_state()},
        {"return_head_frames", return_head_frames_},
        {"last_return_interruption", return_interruption_ ? Json(return_interruption_) : Json(nullptr)},
        {"home_available", bool(home_)},
        {"home_custom", custom_home_},
        {"can_set_home", can_capture(t)},
        {"can_pause_home", home_ && can_return(t, *home_)},
        {"can_pause_sides", can_return(t, sides_pose)},
        {"can_pause_model", can_return(t, model_pose, true)},
        {"hold_error_rad", holding ? Json(error.rad) : Json(nullptr)},
        {"hold_error_joint", error.name()},
        {"hold_error_limit_rad", hold_error_limit},
        {"hold_speed_rad_s", holding ? Json(speed.rad) : Json(nullptr)},
        {"hold_speed_joint", speed.name()},
        {"hold_speed_limit_rad_s", hold_speed_limit},
        {"gravity_scale", active(t) ? Json(published_support_) : Json(nullptr)},
        {"api_online", mode_ == "api" && bool(target_)},
        {"api_available", api_available(t)},
        {"ready", ok},
        {"active", active(t)},
        {"hold_confirmed", confirmed},
        {"runtime_ready", runtime_ready_},
        {"can_reset",
         locked && !restart_ && !fatal_ && ok && online && (confirmed || !(activated_ || ever_))},
        {"can_activate_arms",
         !runtime_ready_ && !activated_ && !vision_sdk_ && !ever_ && !restart_ && !fatal_ && !following_ && !path_ &&
             !locked && ok && !manual_ && !release_sdk_ && (!gait_ || gait_->status().low)},
        {"activation_pending", activation_requested_},
        {"moving", move_target_},
        {"move_preset", preset_ ? Json(preset_->name) : Json(nullptr)},
        {"model_reset_pending", model_reset_pending_},
        {"model_pose_warning", model_pose_warning_ && !manual_},
        {"can_select_vision", selectable && (!activated_ || runtime_ready_)},
        {"can_select_api", selectable && confirmed && runtime_ready_},
        {"q", ok ? Json(frame_->q) : Json(nullptr)},
        {"dq", ok ? Json(frame_->dq) : Json(nullptr)},
        {"battery", ok ? maybe(frame_->battery) : Json(nullptr)},
        {"joints", ok ? maybe(frame_->joints) : Json(nullptr)},
        {"rpy", ok ? maybe(frame_->rpy) : Json(nullptr)},
        {"feedback_age_ms", frame_ ? Json(std::round((t - frame_->stamp) * 1e6) / 1000.) : Json(nullptr)},
        {"simulation", simulation_}};
}
Reply Control::handle(const std::string &role, const std::string &a, const Json &b, double t,
                      double sample_fresh, double target_fresh, double offset_limit) {
    auto it = fields.find(a);
    if (it == fields.end() || (role != "api" && role != "mac") ||
        (a != "status" && role != ((a == "target" || a == "move") ? "api" : "mac")))
        return error(403, "forbidden");
    // Acknowledging a software stop is not a lease or a motion request.
    if (stop_only_ && role == "mac" && a != "status" && a != "stop" && a != "activate" && a != "resume")
        return error(403, "mac_stop_only");
    if (!b.is_object() || b.size() != it->second.size())
        return error(400, "invalid_fields");
    for (auto &k : it->second)
        if (!b.contains(k))
            return error(400, "invalid_fields");
    if (b.contains("supervisor")) {
        if (!b["supervisor"].is_string())
            return error(400, "invalid_supervisor");
        auto &s = b["supervisor"].get_ref<const std::string &>();
        if (s.size() != 32 || s.find_first_not_of("0123456789abcdef") != std::string::npos)
            return error(400, "invalid_supervisor");
    }
    expire(t);
    if ((manual_ || release_sdk_ || (gait_ && gait_->status().switching)) &&
        a != "status" && a != "stop" && a != "heartbeat")
        return error(409, "manual_busy");
    if (restart_ && a != "status" && a != "heartbeat" && a != "stop")
        return error(409, "restart_pending");
    if (a == "supervise") {
        if (!operator_.empty())
            return error(409, "supervision_busy");
    } else if (b.contains("supervisor") && (operator_.empty() || b["supervisor"] != operator_))
        return error(409, "not_supervisor");
    if (a == "heartbeat")
        mac_ = t;
    else if (a == "stop")
        stop("mac_stop", t);
    else if (a == "activate") {
        if (!request_activation(t))
            return error(409, "activation_unavailable");
    }
    else if (a != "status") {
        if (!positive(b["epoch"]))
            return error(400, "invalid_epoch");
        if (b["epoch"] != epoch_)
            return error(409, "stale_epoch");
        if (a == "supervise") {
            operator_ = b["supervisor"].get<std::string>();
            mac_ = t;
            if (!independent_ || mode_ != "vision")
                epoch_ = next(epoch_);
        } else if (a == "release") {
            if (!status(t)["can_release_supervision"].get<bool>())
                return error(409, "release_unavailable");
            operator_.clear();
            mac_ = -INFINITY;
            epoch_ = next(epoch_);
        } else if (a == "restart") {
            if (!reserve(t))
                return error(409, "restart_unavailable");
        } else if (a == "resume") {
            if (!stop_only_ || simulation_)
                return error(403, "forbidden");
            if (!positive(b["runtime_id"]) || !positive(b["sample"]))
                return error(400, "invalid_counter");
            if (b["runtime_id"] != runtime_)
                return error(409, "stale_runtime");
            // Use the headset's stop-only recovery checks, including a
            // measurement taken after the most recent stop and a fresh epoch.
            if (!command("CMD_RESUME", epoch_, b["sample"].get<Id>(), t))
                return error(409, "resume_unavailable");
            reason_ = "mac_resume";
        } else if (a == "reset") {
            if (!status(t)["can_reset"].get<bool>())
                return error(409, "reset_unavailable");
            change("hold", "mac_reset", t);
        } else if (mode_ == "stopped")
            return error(409, "locked");
        else if (a == "move") {
            if (!api_available(t))
                return error(409, "api_unavailable");
            if (!positive(b["sample"]))
                return error(400, "invalid_counter");
            if (b["sample"] <= used_sample_)
                return error(409, "replay");
            if (target_ || !held(t))
                return error(409, "api_unavailable");
            const auto source = std::find_if(history_.rbegin(), history_.rend(),
                                             [&](const auto &s) { return s.id == b["sample"]; });
            if (source == history_.rend() || !source->held || !fresh(t, source->stamp, api_sample_ttl))
                return error(409, "stale_sample");
            const auto &value = b["q"];
            if (!value.is_array() || value.size() != 14 ||
                !std::all_of(value.begin(), value.end(), [](auto &v) { return v.is_number(); }) ||
                !valid_arm(value.get<Arm>()))
                return error(400, "invalid_target");
            const bool claiming = mode_ == "vision";
            if (claiming)
                change("api", "api_move", t);
            if (mode_ != "api")
                return error(409, "api_unavailable");
            used_sample_ = b["sample"];
            preset_.reset();
            playback_.reset();
            sent_hands_.reset();
            target_ = Output{};
            target_->q = value.get<Arm>();
            target_time_ = t;
            target_ttl_ = move_ttl;
            move_target_ = true;
            api_support_ = true;
            reason_ = "api_move";
        }
        else if (a == "mode") {
            if (b["mode"] != "api" && b["mode"] != "vision" && b["mode"] != "hold")
                return error(400, "invalid_mode");
            auto mode = b["mode"].get<std::string>();
            if (mode != "hold" && !status(t)["can_select_" + mode].get<bool>())
                return error(409, "mode_unavailable");
            change(mode, "mac_" + mode, t);
        } else {
            if (!api_available(t))
                return error(409, "api_unavailable");
            if (!positive(b["seq"]) || !positive(b["sample"]))
                return error(400, "invalid_counter");
            if (b["seq"] <= seq_ || b["sample"] <= used_sample_)
                return error(409, "replay");
            if (move_target_)
                return error(409, "api_unavailable");
            auto record = std::find_if(history_.rbegin(), history_.rend(),
                                       [&](auto &s) { return s.id == b["sample"]; });
            const bool claiming = mode_ == "vision";
            if (record == history_.rend() || !fresh(t, record->stamp, sample_fresh) ||
                (claiming && !record->held))
                return error(409, "stale_sample");
            const auto &value = b["q"];
            if (!value.is_array() || value.size() != 14 ||
                !std::all_of(value.begin(), value.end(), [](auto &v) { return v.is_number(); }) ||
                !valid_arm(value.get<Arm>())) {
                if (!claiming)
                    change(stop_only_ ? "vision" : "api", "invalid_target", t);
                return error(400, "invalid_target");
            }
            auto q = value.get<Arm>();
            Peak offset;
            offset.include(record->q, q);
            offset.include(frame_->q, q);
            if (offset.rad > offset_limit) {
                if (!claiming)
                    change(stop_only_ ? "vision" : "api", "target_too_far", t);
                if (offset_limit == n17_first_step_rad)
                    return {409, {{"error", "target_too_far"}, {"selected_delta_rad", offset.rad},
                                  {"selected_joint", offset.name()}, {"limit_rad", offset_limit}}};
                return error(409, "target_too_far");
            }
            // Do not let a rejected first command change the epoch or displace the headset.
            const double observed = record->stamp; // change() clears the previous epoch's history.
            if (claiming)
                change("api", "api_target", t);
            if (mode_ != "api")
                return error(409, "api_unavailable");
            seq_ = b["seq"];
            used_sample_ = b["sample"];
            target_ttl_ = target_fresh;
            playback_.reset();
            preset_.reset();
            sent_hands_.reset();
            target_ = Output{};
            target_->q = q;
            target_time_ = observed;
            reason_ = "api_target";
        }
    }
    return {200, status(t)};
}
Reply Control::model(const Json &v1, double stamp, const std::optional<std::array<Fingers, 2>> &hands,
                     double t) {
    if (!fresh(t, stamp, n17_sample_ttl))
        return error(409, "stale_sample");
    if (hands)
        for (auto &hand : *hands)
            for (double x : hand)
                if (!(x >= 0 && x <= 1))
                    return error(400, "invalid_finger");
    auto result = handle("api", "target", v1, t, n17_sample_ttl, n17_target_ttl, n17_first_step_rad);
    if (result.first == 200) {
        api_support_ = true;
        target_time_ = std::min(target_time_, stamp);
        target_->hands = hands;
    }
    return result;
}

void Control::hand_feedback(const std::optional<Hands> &measured, double t) {
    if (measured && valid_hands(*measured)) {
        measured_hands_ = measured;
        hand_feedback_at_ = t;
    } else {
        measured_hands_.reset();
        hand_feedback_at_ = -INFINITY;
        // Revoke before a 250 Hz repeat can publish either half of an old pair.
        if (path_ && path_->open_hands)
            interrupt_return(t, "hand_lost");
        else if (mode_ == "api" && target_ && target_->hands && (preset_ || playback_))
            change(stop_only_ ? "vision" : "api", "hand_feedback_expired", t);
    }
}

bool Control::reset_confirmed(double t) const {
    return sent_hands_ && closure(*sent_hands_) == 0 && measured_hands_ &&
           fresh(t, hand_feedback_at_, .15) && closure(*measured_hands_) <= open_tolerance;
}

Reply Control::preset(const Json &b, const std::optional<Hands> &measured, double t) {
    if (!b.is_object() || b.size() != 3 || !b.contains("epoch") || !b.contains("sample") ||
        !b.contains("preset") || (b["preset"] != "model" && b["preset"] != "sides"))
        return error(400, "invalid_fields");
    expire(t);
    const bool reset = b["preset"] == "model";
    if (reset && (!measured || !valid_hands(*measured)))
        return error(409, "hand_feedback_expired");
    const auto &goal = reset ? model_pose : sides_pose;
    auto result = handle("api", "move", {{"epoch", b["epoch"]}, {"sample", b["sample"]}, {"q", goal}}, t);
    if (result.first != 200)
        return result;
    // One common phase preserves arm coordination. The peak speed of the
    // cubic is 1.5 times the mean speed; output() also limits late ticks.
    const auto duration = 1.5 * std::max(distance(sent_, goal) / api_arm_speed,
                                         reset ? closure(*measured) / api_hand_speed : 0.);
    preset_ = Preset{b["preset"].get<std::string>(), {sent_, reset ? measured : std::nullopt},
                     std::max(.4, duration)};
    if (reset) {
        model_pose_warning_ = false;
        model_reset_pending_ = true;
        hand_feedback(measured, t);
        sent_hands_ = measured;
        target_->hands = Hands{};
    }
    return {200, status(t)};
}

Reply Control::model_plan(const Json &ids, double stamp, const ModelPlan &plan,
                          const std::optional<Hands> &measured, double t) {
    const bool three_views = ids.is_object() && ids.value("profile", Json(nullptr)) == "checkpoint-12000";
    if (!ids.is_object() || ids.size() != (three_views ? 4 : 3) || !ids.contains("epoch") || !ids.contains("sample") ||
        !ids.contains("seq"))
        return error(400, "invalid_fields");
    expire(t);
    if (model_reset_pending_ && !manual_)
        return error(409, "model_reset_pending");
    if (!fresh(t, stamp, n17_sample_ttl))
        return error(409, "stale_sample");
    if (!fresh(t, stamp, n17_plan_horizon))
        return error(409, "horizon_elapsed");
    if (playback_ && stamp <= playback_->stamp && ids["epoch"] == epoch_)
        return error(409, "replay");
    const bool hands = plan.front().hands.has_value();
    if (hands && (!measured || !valid_hands(*measured)))
        return error(409, "hand_feedback_expired");
    const double age = t - stamp;
    const auto first = std::min<size_t>(size_t(age / n17_step_seconds), plan.size() - 1);
    auto sample = std::find_if(history_.rbegin(), history_.rend(),
                               [&](const auto &s) { return s.id == ids["sample"]; });
    if (manual_) {
        const auto &m = *manual_;
        if (mode_ != "manual" || m.mode != "mobile" || !m.vla || m.three_views != three_views ||
            m.releasing || m.entering || !m.sdk || !m.waist || m.weight < 1 || !gait_ ||
            !gait_->status().sdk_authority || !hands ||
            !active(t) || !ready(t) || !fresh(t, frame_->stamp, .1) || !measured_hands_ ||
            !fresh(t, hand_feedback_at_, .15) || t >= m.vla_deadline)
            return error(409, "api_unavailable");
        if (ids["epoch"] != epoch_ || !positive(ids["seq"]) || !positive(ids["sample"]) ||
            ids["seq"] <= seq_ || ids["sample"] <= used_sample_)
            return error(409, "replay");
        if (sample == history_.rend() || !fresh(t, sample->stamp, n17_sample_ttl) ||
            sample->stamp < m.vla_since || stamp < m.vla_since - .15)
            return error(409, "stale_sample");
    }
    // Validate finiteness, clamp finite arm/finger knots into safe limits, and
    // warn (instead of stopping VLA) if any reachable knot exceeds 0.40 rad.
    ModelPlan safe = plan;
    double worst_delta = 0;
    int worst_joint = -1;
    for (size_t i = 0; i < safe.size(); ++i) {
        auto &p = safe[i];
        if (p.hands.has_value() != hands)
            return error(400, "invalid_finger");
        if (hands) {
            for (size_t side = 0; side < 2; ++side)
                for (size_t j = 0; j < 6; ++j) {
                    double &v = (*p.hands)[side][j];
                    if (!std::isfinite(v))
                        return error(400, "invalid_finger");
                    if (v < 0. || v > 1.) {
                        record_vla_warning(29 + int(6 * side + j), "vla_range_clamped", v, v < 0. ? 0. : 1., t);
                        v = std::clamp(v, 0., 1.);
                    }
                }
        }
        for (size_t j = 0; j < p.q.size(); ++j) {
            if (!std::isfinite(p.q[j]))
                return error(400, "invalid_target");
            if (!in_arm_range(j, p.q[j])) {
                record_vla_warning(15 + int(j), "vla_range_clamped", p.q[j],
                                   p.q[j] < arm_lower[j] ? arm_lower[j] : arm_upper[j], t);
                p.q[j] = std::clamp(p.q[j], arm_lower[j], arm_upper[j]);
            }
        }
        if (i >= first && frame_ && sample != history_.rend()) {
            for (size_t j = 0; j < 14; ++j) {
                const double d = std::max(std::abs(sample->q[j] - p.q[j]), std::abs(frame_->q[j] - p.q[j]));
                if (d > worst_delta) {
                    worst_delta = d;
                    worst_joint = 15 + int(j);
                }
            }
        }
    }
    if (worst_delta > n17_first_step_rad)
        record_vla_warning(worst_joint, "vla_step_clamped", worst_delta, n17_first_step_rad, t);
    // The SDK writer is already owned by the operator. Only install a
    // bounded arm/hand trajectory. No mode, locomotion or lease changes.
    if (manual_) {
        auto &m = *manual_;
        seq_ = ids.at("seq");
        used_sample_ = ids.at("sample");
        m.vla_deadline = t + 6.0;
        m.positioned = false;
        m.holding_fingers = false;
        if (!m.fingers) {
            for (int i = 0; i < 12; ++i)
                m.cursor[29+i] = m.goal[29+i] = (*measured)[i/6][i%6];
            m.fingers = true;
        }
        Hands entry{};
        for (int i = 0; i < 12; ++i)
            entry[i/6][i%6] = m.cursor[29+i];
        const double end = std::min(stamp + n17_playback_limit,
                                    std::max(stamp + n17_plan_horizon, t + age + .10));
        playback_ = Playback{safe, {sent_, entry}, stamp, t, end};
        return {200, {{"step", first}, {"hands", true}}};
    }
    Json body = ids;
    body.erase("profile");
    body["q"] = safe[first].q;
    const auto previous = sent_hands_;
    // Low-level VLA plans also warn-and-follow rather than aborting on large deltas;
    // Control::output() still rate-limits all arm motion to api_arm_speed (0.35 rad/s).
    auto result = handle("api", "target", body, t, n17_sample_ttl, n17_target_ttl, INFINITY);
    if (result.first != 200)
        return result;
    api_support_ = true;
    target_time_ = std::min(target_time_, stamp);
    target_->hands = safe[first].hands;
    if (hands) {
        hand_feedback(measured, t);
        sent_hands_ = previous ? previous : measured;
    }
    // Retain absolute observation time. Only the unused tail can be stretched
    // to cover the next inference (estimated age plus 100 ms of jitter).
    // Never loop a chunk or extend the lease when the next prediction stalls.
    const double end = std::min(stamp + n17_playback_limit,
                                std::max(stamp + n17_plan_horizon, t + age + .10));
    playback_ = Playback{safe, {sent_, sent_hands_}, stamp, t, end};
    result.second["step"] = first;
    result.second["hands"] = hands;
    return result;
}

void Control::sample_playback(Output &o, double t) const {
    const auto &p = *playback_;
    const double progress = std::clamp((t - p.begin) / (p.end - p.begin), 0., 1.);
    const double phase = mix(p.begin - p.stamp, n17_plan_horizon, progress) / n17_step_seconds;
    const auto i = std::min<size_t>(size_t(phase), p.plan.size() - 1);
    const auto &a = p.plan[i];
    const auto &b = p.plan[std::min(i + 1, p.plan.size() - 1)];
    // Cross-fade from what actually went out, not the previous prediction's
    // endpoint. Even identical camera frames can yield jagged adjacent rows.
    const double blend = smooth((t - p.begin) / .10);
    auto value = [&](double from, double x, double y) {
        return mix(from, mix(x, y, phase - i), blend);
    };
    for (size_t j = 0; j < o.q.size(); ++j)
        o.q[j] = value(p.entry.q[j], a.q[j], b.q[j]);
    if (o.hands)
        for (size_t side = 0; side < 2; ++side)
            for (size_t j = 0; j < 6; ++j)
                (*o.hands)[side][j] = value((*p.entry.hands)[side][j], (*a.hands)[side][j],
                                            (*b.hands)[side][j]);
}
void Control::interpolate(Output &o, double t, double dt) {
    if (playback_) {
        const auto &p = *playback_;
        if (t >= p.end) {
            // Preserve the API lease but freeze the last successful position.
            // In particular, never keep chasing an unachieved final knot.
            o.q = target_->q = sent_;
            o.hands.reset();
            target_->hands.reset();
            playback_.reset();
            sent_hands_.reset();
            return;
        }
        o.valid_until = std::min(o.valid_until, p.end);
        sample_playback(o, t);
    } else if (preset_) {
        const double phase = smooth((t - target_time_) / preset_->duration);
        for (size_t j = 0; j < o.q.size(); ++j)
            o.q[j] = mix(preset_->entry.q[j], target_->q[j], phase);
        if (o.hands)
            for (size_t side = 0; side < 2; ++side)
                for (size_t j = 0; j < 6; ++j)
                    (*o.hands)[side][j] = (1 - phase) * (*preset_->entry.hands)[side][j];
    }
    if (o.hands && sent_hands_) {
        const double step = api_hand_speed * dt;
        for (size_t side = 0; side < 2; ++side)
            for (size_t j = 0; j < 6; ++j) {
                double old = (*sent_hands_)[side][j];
                auto &value = (*o.hands)[side][j];
                value = std::clamp(value, std::max(0., old - step), std::min(1., old + step));
            }
    }
}

void Control::replace_tracking(double t) {
    const bool driving = following_ || path_.has_value();
    expire(t);
    xr_ = -INFINITY;
    lost_ = false;
    if (driving) {
        // The new session has no pose continuity with the old one. Revoke the
        // writer and latch the same operator stop as the red headset button.
        stop("vision_stop_emergency", t);
    } else if (mode_ == "vision" || emergency()) {
        // Invalidate requests in flight without changing the hold, emergency
        // source, startup state, or an independent API writer.
        epoch_ = next(epoch_);
        history_.clear();
        since_ = t;
    }
}
void Control::return_head(Id instance, Id epoch, Id ms, bool tracked, double received, double t) {
    // Never revive an expired path or make a headset pose count as a pair
    // of hands for preparation, following, a second return, or capture.
    expire(t);
    if (!path_ || instance != runtime_ || epoch != epoch_ || received <= since_ ||
        ms <= path_->head_ms || ms > max_id)
        return;
    if (!tracked) {
        pulse(received, false, t, true);
        return;
    }
    // The two devices have different monotonic clocks. Bound the effective
    // receipt time by source progress so queued packets cannot buy extra time.
    const double source = ms / 1000.;
    path_->clock_offset = std::min(path_->clock_offset, received - source);
    const double stamp = std::min(received, source + path_->clock_offset);
    if (stamp <= xr_ || !fresh(t, stamp, .25))
        return;
    path_->head_ms = ms;
    ++return_head_frames_;
    xr_ = stamp;
}
void Control::pulse(double stamp, bool tracked, double t, bool missing) {
    expire(t);
    if (!tracked || !fresh(t, stamp, .25)) {
        if (missing && following_ && runtime_ready_ && std::isfinite(used_) && active(t) && ready(t)) {
            invalid_ = t;
            need_pair_ = true;
            recovery_ = -INFINITY;
            reason_ = "tracking_wait";
            return;
        }
        if (std::isfinite(xr_)) {
            xr_ = -INFINITY;
            lost_ = true;
            if (mode_ == "vision")
                history_.clear();
        }
        if (path_)
            interrupt_return(t, missing ? "invalid_tracking" : "disconnected");
        else if (following_)
            change("vision", "tracking_lost", t);
        return;
    }
    if (stamp < xr_ || (path_ && path_->head_ms))
        return;
    if (lost_) {
        if (mode_ == "vision") {
            history_.clear();
            if (!following_ && !path_)
                since_ = t;
        }
        lost_ = false;
    }
    xr_ = stamp;
}
bool Control::command(const std::string &verb, Id e, Id sample, double t, bool recording) {
    expire(t);
    if (verb == "CMD_ESTOP") {
        stop("vision_stop_emergency", t);
        xr_ = -INFINITY;
        return true;
    }
    if (manual_ || release_sdk_ || (gait_ && gait_->status().switching))
        return false;
    const bool preempt = stop_only_ && mode_ == "api" && verb == "CMD_START";
    if (mode_ != "vision" && !preempt && verb != "CMD_RESUME")
        return false;
    if (verb == "CMD_PAUSE") {
        if (path_)
            interrupt_return(t, "cancelled");
        else if (following_ || (return_state() == "idle" && reason_ != "vision_stop"))
            change("vision", "vision_stop", t);
        xr_ = -INFINITY;
        return true;
    }
    if (!e || e != epoch_)
        return false;
    const bool current = std::any_of(history_.rbegin(), history_.rend(), [&](const Sample &s) {
        return sample == s.id && t >= s.stamp && t <= s.stamp + .7 &&
               (reason_ != "vision_return_interrupted" || s.held);
    });
    if (verb == "CMD_RESUME") {
        if (!current || recording || !can_resume(t))
            return false;
        change("vision", "vision_resume", t);
        xr_ = -INFINITY;
        lost_ = false;
        return true;
    }
    if (verb == "CMD_RESTART")
        return current && !recording && reserve(t);
    if (verb == "CMD_START") {
        bool start_sdk = false;
        std::optional<Waist> sdk_waist;
        if (vision_sdk_) {
            if (!gait_ || !gait_->status().sdk_authority || gait_->status().switching)
                return false;
        } else if (!activated_ && gait_) {
            const auto g = gait_->status();
            const bool can_low = g.known && !g.switching && (g.low || (g.ai && (g.fsm == 0 || g.fsm == 1)));
            const bool can_sdk = !g.switching && g.sdk_authority && frame_ && frame_->joints;
            if (!can_low) {
                if (!can_sdk)
                    return false;
                sdk_waist = valid_waist(*frame_->joints);
                if (!sdk_waist)
                    return false;
                start_sdk = true;
            }
        }
        if (reason_ == "vision_return_interrupted" && (!held(t) || xr_ <= since_))
            return false;
        if (!current || following_ || path_ || (activated_ && !runtime_ready_) || !ready(t) ||
            (!independent_ && !fresh(t, mac_, 1.2)) || !fresh(t, xr_, .25) || xr_ < since_)
            return false;
        change("vision", "vision_start", t, true);
        if (following_ && start_sdk) {
            vision_sdk_ = true;
            vision_sdk_weight_ = 0;
            vision_sdk_progress_ = 0;
            vision_sdk_waist_ = sdk_waist;
            runtime_ready_ = true;
            restart_window_ = false;
            if (capture_home_) {
                capture_home_ = false;
                if (count_ >= 3 && frame_->stamp - steady_ >= .12)
                    home_ = frame_->q;
            }
        }
        return following_;
    }
    if (verb == "CMD_PAUSE_HOME" || verb == "CMD_PAUSE_MODEL" || verb == "CMD_PAUSE_SIDES") {
        const bool saved = verb == "CMD_PAUSE_HOME";
        const bool model = verb == "CMD_PAUSE_MODEL";
        if (!current || recording || (saved && !home_))
            return false;
        const Arm &goal = saved ? *home_ : (model ? model_pose : sides_pose);
        // A stale tap is not a pause. Only accepting a complete trajectory
        // may revoke the current tracking writer and advance the epoch.
        if (!can_return(t, goal, model))
            return false;
        blend_ = published_support_;
        Path path{sent_, goal, return_duration(goal, model), blend_};
        path.open_hands = model;
        path.goal_support = vision_sdk_ ? 0. : (!saved || custom_home_ ? 1. : blend_);
        change("vision", "vision_return", t);
        if (mode_ != "vision")
            return false;
        path_ = path;
        return_head_frames_ = 0;
        return true;
    }
    return false;
}
bool Control::leave_standby(Id e, double t) {
    expire(t);
    if (left_standby_ || restart_ || activated_ || ever_ || e != epoch_ || !following_ || !ready(t))
        return false;
    left_standby_ = true;
    restart_window_ = false;
    return true;
}
bool Control::request_activation(double t) {
    expire(t);
    if (activation_requested_ || runtime_ready_)
        return true; // Idempotent while pending or already activated.
    if (gait_ && !gait_->status().low)
        return false;
    if (activated_ || ever_ || restart_ || fatal_ || following_ || path_ || mode_ == "stopped" || !ready(t))
        return false;
    activation_requested_ = true;
    restart_window_ = false;
    return true;
}
bool Control::activate(Id e, double t, const std::function<bool()> &start) {
    expire(t);
    const bool headset = left_standby_ && following_;
    const bool mac = activation_requested_;
    if ((!headset && !mac) || activated_ || ever_ || restart_ || e != epoch_ || !ready(t))
        return false;
    left_standby_ = activated_ = true;
    activation_requested_ = false;
    restart_window_ = false;
    if (capture_home_) {
        capture_home_ = false;
        if (count_ >= 3 && frame_->stamp - steady_ >= .12)
            home_ = frame_->q;
    }
    try {
        if (!start()) {
            fault("activation_failed", t, true);
            return false;
        }
    } catch (...) {
        fault("activation_failed", t, true);
        return false;
    }
    runtime_ready_ = true;
    api_support_ = mac && !following_ && mode_ != "stopped";
    return true;
}
bool Control::vision(Id e, const Output &out, double stamp, double t) {
    expire(t);
    if (epoch_ != e || !following_)
        return false;
    if (!fresh(t, stamp, gap))
        return false;
    if (stamp < since_ || stamp <= target_time_ || stamp <= invalid_ || !active(t))
        return false;
    if (!valid_arm(out.q) || !std::isfinite(maxabs(out.effort)) ||
        !(out.gravity_scale >= 0 && out.gravity_scale <= 1)) {
        change("vision", "invalid_ik", t);
        return false;
    }
    if (out.hands)
        for (const auto &hand : *out.hands)
            for (double x : hand)
                if (!(x >= 0 && x <= 1)) {
                    change("vision", "invalid_ik", t);
                    return false;
                }
    if (std::isfinite(invalid_) || (target_ && stamp - target_time_ >= gap)) {
        invalid_ = -INFINITY;
        need_pair_ = true;
        recovery_ = -INFINITY;
    } else if (need_pair_) {
        need_pair_ = false;
        recovery_ = t;
    }
    target_ = out;
    // Re-enter the usual startup ramp from the current support level.
    target_->gravity_scale += interrupted_support_ * (1. - out.gravity_scale);
    target_time_ = stamp;
    xr_ = std::max(xr_, stamp);
    wait_ = -INFINITY;
    reason_ = need_pair_ ? "tracking_wait" : "vision_target";
    return true;
}
bool Control::permits(const Output &c, double t) {
    expire(t);
    if (c.source == "manual")
        return manual_ && !manual_->submitted && epoch_ == c.epoch && t < c.valid_until && ready(t) &&
               fresh(t, frame_->stamp, .1) && active(t) && c.arm_sdk == manual_->sdk &&
               (!c.hands || (measured_hands_ && fresh(t, hand_feedback_at_, .15)));
    if (epoch_ != c.epoch || !(t < c.valid_until) || !runtime_ready_ || !ready(t) ||
        !fresh(t, frame_->stamp, .1) || !active(t) || c.arm_sdk != vision_sdk_ ||
        (vision_sdk_ && (!gait_ || !gait_->status().sdk_authority)))
        return false;
    if (c.source == "vision")
        return following_ && target_ && !need_pair_ && fresh(t, target_time_, gap);
    if (c.source == "api")
        return mode_ == "api" && target_ && c.api_sample == used_sample_;
    if (c.source == "return")
        return path_ && (!c.hands || (path_->open_hands && measured_hands_ && fresh(t, hand_feedback_at_, .15)));
    return c.source == "hold";
}
Output Control::output(double t) {
    if (!hold_)
        hold_ = frame_->q;
    if (following_ && !target_ && !std::isfinite(wait_))
        wait_ = t;
    if (std::isfinite(last_) && distance(sent_, frame_->q) > .2) {
        // Warn instead of locking VLA; bounded_arm_command still clips writes safely.
        double worst = 0;
        int joint = -1;
        for (int k = 0; k < 14; ++k) {
            const double d = std::abs(sent_[k] - frame_->q[k]);
            if (d > worst) {
                worst = d;
                joint = 15 + k;
            }
        }
        low_tracking_warning_ = JointWarning{joint, "arm_tracking", worst, .2};
        low_tracking_warning_until_ = t + 2.5;
    }
    bool arrived = move_target_ && target_ && source_ == "api" &&
                   distance(sent_, target_->q) <= (preset_ ? 1.e-6 : .005) &&
                   distance(frame_->q, target_->q) <= hold_error_limit && maxabs(frame_->dq) <= hold_speed_limit;
    if (move_target_ && preset_) {
        // Acknowledging a DDS command is not proof that a finger opened.
        if (!arrived || t < target_time_ + preset_->duration ||
            (target_->hands && !reset_confirmed(t)))
            preset_->settled = -INFINITY;
        else if (!std::isfinite(preset_->settled))
            preset_->settled = frame_->stamp;
        arrived = std::isfinite(preset_->settled) && frame_->stamp - preset_->settled >= .12;
    }
    if (arrived) {
        Arm reached = target_->q;
        if (preset_ && preset_->name == "model")
            model_reset_pending_ = false;
        target_.reset();
        sent_hands_.reset();
        move_target_ = false;
        target_ttl_ = api_target_ttl;
        hold_ = reached;
        reason_ = "api_move_done";
    }
    const double dt = std::clamp(t - last_, 0., .05);
    Output o;
    o.epoch = epoch_;
    o.source = "hold";
    if (path_) {
        auto &p = *path_;
        if (p.settling) {
            if (t - since_ >= .7) {
                interrupt_return(t, "unsettled");
                xr_ = -INFINITY;
                o.epoch = epoch_;
                o.q = *hold_;
                o.gravity_scale = interrupted_support_;
                return o;
            }
            if (source_ != "return" || xr_ <= since_ || distance(frame_->q, p.origin) > .04 ||
                maxabs(frame_->dq) > .15)
                p.settled = -INFINITY;
            else if (!std::isfinite(p.settled))
                p.settled = frame_->stamp;
            else if (frame_->stamp - p.settled >= .12) {
                p.settled = -INFINITY;
                p.settling = false;
                if (p.open_hands) {
                    p.initial_hands = *measured_hands_;
                    sent_hands_ = p.initial_hands;
                }
            }
            o.q = p.origin;
            o.source = "return";
            o.gravity_scale = blend_;
            return o;
        }
        if (source_ == "return" && xr_ > since_)
            p.elapsed = std::min(p.duration, p.elapsed + dt);
        const double u = p.elapsed / p.duration;
        o.source = "return";
        const double ease = (1 - u) * (1 - u) * (1 + 2 * u);
        o.gravity_scale = blend_ * ease + p.goal_support * (1 - ease);
        const double b = std::clamp(u * u * u * (10 + u * (6 * u - 15)), 0., 1.);
        if (p.open_hands) {
            o.hands.emplace();
            for (size_t side = 0; side < 2; ++side)
                for (size_t j = 0; j < 6; ++j)
                    (*o.hands)[side][j] = std::max((1 - b) * p.initial_hands[side][j],
                                                    (*sent_hands_)[side][j] - dt * api_hand_speed);
        }
        if (u < 1) {
            for (size_t i = 0; i < 14; i++)
                o.q[i] = p.origin[i] + b * (p.goal[i] - p.origin[i]);
        } else {
            o.q = p.goal;
            if (distance(sent_, p.goal) > 1e-6 || distance(frame_->q, p.goal) > .04 ||
                maxabs(frame_->dq) > .15 || (p.open_hands && !reset_confirmed(t)))
                p.settled = -INFINITY;
            else if (!std::isfinite(p.settled))
                p.settled = frame_->stamp;
            else if (frame_->stamp - p.settled >= .12) {
                hold_ = p.goal;
                interrupted_support_ = o.gravity_scale;
                if (p.open_hands) {
                    model_reset_pending_ = model_pose_warning_ = false;
                    o.hands.reset();
                    sent_hands_.reset();
                }
                path_.reset();
                reason_ = "vision_home";
                history_.clear();
                since_ = t;
                xr_ = -INFINITY;
                o.source = "hold";
            }
        }
        return o;
    }
    if (following_ && target_ && (need_pair_ || used_ == target_time_ || t - target_time_ >= gap)) {
        freeze(t);
        if (t - target_time_ >= gap)
            reason_ = "tracking_wait";
    } else if (target_ && !source_.empty() && !(mode_ == "api" && used_ == target_time_)) {
        o = *target_;
        o.epoch = epoch_;
        o.source = mode_;
        o.valid_until = target_time_ + (following_ ? gap : target_ttl_);
        if (mode_ == "api") {
            o.api_sample = used_sample_;
            if (preset_ || playback_)
                interpolate(o, t, dt);
        }
        double bound = dt * (following_ ? 1. : api_arm_speed);
        if (following_ && std::isfinite(recovery_)) {
            double x = std::clamp((t - recovery_) / .5, 0., 1.);
            bound *= x * x * (3 - 2 * x);
            if (x >= 1)
                recovery_ = -INFINITY;
        }
        for (size_t i = 0; i < 14; i++)
            o.q[i] = sent_[i] + std::clamp(o.q[i] - sent_[i], -bound, bound);
        return o;
    }
    o.q = *hold_;
    o.effort = hold_effort_;
    // A missed IK update freezes motion, not gravity support. During motion
    // freeze() selects feedback instead of the last goal, so publish() must
    // recompute gravity at the held pose. Only a successful vision write in
    // this epoch establishes support. Never replay its goal, hands or lease.
    if (following_ && !vision_sdk_ && confirmed_write_)
        o.gravity_scale = confirmed_write_->gravity_scale;
    else if (!std::isfinite(used_))
        o.gravity_scale = interrupted_support_;
    return o;
}
bool Control::step(const Frame &input, double t, const Writer &emit) {
    expire(t);
    const double stamp = input.stamp;
    // Preserve the first failing sample, including the original limits. Do
    // not mask a real feedback fault during a handover or a gait interruption.
    const auto invalid = [&](const char *issue, int axis, double value, double limit) {
        if (!feedback_issue_ && (mode_ != "stopped" || emergency())) {
            feedback_issue_ = issue;
            feedback_joint_ = axis;
            feedback_value_ = value;
            feedback_limit_ = limit;
        }
        frame_.reset();
        count_ = 0;
        fault("invalid_feedback", t);
        return false;
    };
    if (!fresh(t, stamp, .15))
        return invalid("feedback_time", -1, t - stamp, .15);
    for (int k = 0; k < 14; ++k) {
        if (!in_arm_range(k, input.q[k]))
            return invalid("arm_range", k+15, input.q[k],
                           input.q[k] < arm_lower[k] ? arm_lower[k] : arm_upper[k]);
        if (!(std::abs(input.dq[k]) <= 15))
            return invalid("arm_speed", k+15, input.dq[k], 15);
        if (std::abs(input.dq[k]) > 5) {
            arm_speed_warning_ = JointWarning{k + 15, "arm_speed", std::abs(input.dq[k]), 5.};
            arm_speed_warning_until_ = t + 2.5;
        }
    }
    if (frame_) {
        const double dt = stamp - frame_->stamp;
        if (dt == 0 && input.q == frame_->q && input.dq == frame_->dq)
            return false;
        if (!(dt > 0))
            return invalid("feedback_time", -1, dt, 0);
        for (int k = 0; k < 14; ++k) {
            const double diff = std::abs(input.q[k] - frame_->q[k]);
            if (diff > .25 + 15 * dt)
                return invalid("arm_jump", k+15, diff, .25 + 15 * dt);
        }
    }
    if (capture_home_) {
        if (maxabs(input.dq) > .15)
            count_ = 0;
        else {
            if (count_ == 0 || !frame_ || !fresh(stamp, frame_->stamp, .15) ||
                distance(reference_, input.q) > .04) {
                steady_ = stamp;
                reference_ = input.q;
                count_ = 0;
            }
            ++count_;
        }
    }
    frame_ = input;
    sample_ = next(sample_);
    if (frame_->battery && !(*frame_->battery >= 0 && *frame_->battery <= 100))
        frame_->battery.reset();
    if ((mode_ == "api" || mode_ == "vision" || manual_ ||
         (stop_only_ && mode_ == "stopped" && (emergency() || !last_manual_mode_.empty()))) &&
        stamp >= since_) {
        history_.push_back({sample_, stamp, input.q, false, maxabs(input.dq) <= .15});
        if (history_.size() > (mode_ == "api" && !stop_only_ ? 32u : 256u))
            history_.pop_front();
    }
    if (manual_ || release_sdk_)
        return manual_step(t, emit);
    if (!emit || (!activated_ && !vision_sdk_)) {
        if (ever_) {
            fault("writer_unavailable", t);
            last_ = -INFINITY;
            source_.clear();
        }
        return true;
    }
    if (!std::isfinite(last_) && mode_ != "stopped")
        hold_ = input.q;
    if (!vision_sdk_)
        ever_ = true;
    auto o = output(t);
    if (vision_sdk_) {
        const double dt = std::isfinite(last_) ? std::clamp(t - last_, 0., .04) : 0.;
        vision_sdk_progress_ = std::min(2.0, vision_sdk_progress_ + dt);
        const double u = std::clamp(vision_sdk_progress_ / 2.0, 0., 1.);
        vision_sdk_weight_ = u * u * (3. - 2. * u);
        o.arm_sdk = true;
        o.arm_weight = vision_sdk_weight_;
        o.gravity_scale = 0;
        o.effort = {};
        if (vision_sdk_weight_ > 0) {
            const auto measured = frame_->joints ? valid_waist(*frame_->joints) : std::nullopt;
            if (!measured) {
                release_vision_sdk(t);
                fault("waist_feedback_invalid", t);
                return false;
            }
            if (vision_sdk_weight_ < 1. || !vision_sdk_waist_) {
                vision_sdk_waist_ = measured;
                o.waist = measured;
            } else {
                Waist wq{};
                for (int k = 0; k < 3; ++k) {
                    const int id = 12 + k;
                    const double lo = manual_from_deg(id, manual_joints[id].min_deg);
                    const double hi = manual_from_deg(id, manual_joints[id].max_deg);
                    wq[k] = std::clamp(std::clamp((*vision_sdk_waist_)[k], (*measured)[k] - .11, (*measured)[k] + .11), lo, hi);
                }
                o.waist = wq;
            }
        }
    }
    if (!vision_sdk_ && api_support_ && mode_ != "stopped" && (o.source == "api" || o.source == "hold")) {
        // Match the headset's two-second support ramp. A late tick cannot
        // skip ahead. Runtime computes bounded gravity at this output's q,
        // including the very first hold after the API target was revoked.
        const double dt = std::isfinite(last_) ? std::clamp(t - last_, 0., .05) : 0.;
        o.gravity_scale = std::min(1., published_support_ + dt / 2.);
        o.effort = {};
    }
    Publication result = Publication::failed;
    try {
        result = emit(o);
    } catch (...) {
    }
    if (result.result == Publication::skipped && (o.source == "vision" || o.source == "api")) {
        // No acknowledgement. Consume the missed input without advancing the last successful write.
        used_ = target_time_;
        if (o.source == "api") {
            hold_ = sent_;
            hold_effort_ = {};
        }
        return false;
    }
    if (result.result != Publication::sent) {
        last_ = -INFINITY;
        source_.clear();
        fault("writer_failed", t);
        return false;
    }
    last_ = t;
    published_support_ = o.gravity_scale;
    sent_ = o.q;
    source_ = o.source;
    if (o.hands && ((source_ == "api" && (preset_ || playback_)) || source_ == "return"))
        sent_hands_ = o.hands;
    if (source_ == "return" && path_)
        path_->support = o.gravity_scale;
    if ((mode_ == "vision" || mode_ == "api") && !history_.empty() && history_.back().id == sample_)
        history_.back().held = held(t);
    if (source_ == "vision") {
        used_ = target_time_;
        hold_effort_ = {};
        confirmed_write_ = o;
        blend_ = o.gravity_scale;
    }
    return true;
}
} // namespace g1
