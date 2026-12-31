#include "g1/device.hpp"
#include "g1/manual_joints.hpp"
#include <Eigen/Geometry>

namespace g1 {
namespace {
constexpr double lease_seconds = manual_lease;
constexpr double manual_tracking_limit = .108;
// Torso-relative G1 driver order, from coke26d_full's initial state.
constexpr Arm coke_start{.34, .23, .03, -.60, 0, .18, .12,
                         .34, -.23, -.03, -.60, 0, .18, -.12};
constexpr double hand_tolerance = .08;
constexpr double finger_tracking_limit = .22;
constexpr double release_speed = .25; // commanded peak rad/s, below manual 15 deg/s
constexpr double release_blend = 3.;
// 0.06 rad in 0.9 s with cubic easing: <= 0.10 rad/s and <= 0.445 rad/s²,
// below both the 8°/s lower-body and 15°/s arm speed limits.
constexpr double alignment_duration = .90;
constexpr double alignment_deadband = .002;
double ease(double u) {
    u = std::clamp(u, 0., 1.);
    return u * u * (3. - 2. * u);
}
constexpr double reset_lead = .12; // fraction of calibrated travel, below the .22 tracking stop
Reply rejected(int code, const char *reason) { return {code, {{"error", reason}}}; }
bool number(const Json &v) { return v.is_number() && std::isfinite(v.get<double>()); }
bool positive_id(const Json &v) { return v.is_number_integer() && v > 0 && v <= max_id; }
// Pre-stand readiness requires real feedback and the operator's explicit
// confirmation. The balance handoff separately requires level locked standing.
bool has_attitude(const Reading &r) {
    return r.body.rpy && std::isfinite((*r.body.rpy)[0]) && std::isfinite((*r.body.rpy)[1]);
}
bool within_tilt(const Reading &r, double bound) {
    return has_attitude(r) && std::abs((*r.body.rpy)[0]) < bound && std::abs((*r.body.rpy)[1]) < bound;
}
// G1-29's locked stand can pitch the pelvis forward over bent knees. Check
// BOTH sole normals from the measured PR joints in that specific phase.
// This measures orientation, never ground contact or load.
bool locked_stance(const Reading &r) {
    if (!r.body.joints || !has_attitude(r) || !r.joint_data || r.joint_data->mode_pr != 0)
        return false;
    const auto &q = *r.body.joints;
    const auto &imu = *r.body.rpy;
    if (std::abs(imu[0]) >= .14 || imu[1] < .14 || imu[1] >= .21)
        return false;
    using V = Eigen::Vector3d;
    using R = Eigen::Matrix3d;
    auto rx = [](double a) { return Eigen::AngleAxisd(a, V::UnitX()); };
    auto ry = [](double a) { return Eigen::AngleAxisd(a, V::UnitY()); };
    auto rz = [](double a) { return Eigen::AngleAxisd(a, V::UnitZ()); };
    // World yaw leaves Z unchanged. Both IMU mounts in g1_body29_hand14.urdf
    // have zero fixed RPY. Require agreement under either IMU convention.
    const R measured = (ry(imu[1]) * rx(imu[0])).toRotationMatrix();
    const R waist = (rz(q[12]) * rx(q[13]) * ry(q[14])).toRotationMatrix();
    const R pelvis_from_torso = measured * waist.transpose();
    constexpr double hip = .1749; // opposite hip-roll and knee origin rotations
    for (int i : {0, 6}) {
        if (!(q[i+3] > .30 && q[i+3] < 1.0))
            return false;
        const V normal = ry(q[i] - hip) * rx(q[i+1]) * rz(q[i+2]) *
                         ry(hip + q[i+3] + q[i+4]) * rx(q[i+5]) * V::UnitZ();
        if (!((measured * normal).z() > std::cos(.07) &&
              (pelvis_from_torso * normal).z() > std::cos(.07)))
            return false;
    }
    return true;
}
bool level_for_balance(const Reading &r, int fsm) {
    return within_tilt(r, .14) || (fsm == 4 && locked_stance(r));
}
bool lower_in_range(const std::array<double, 29> &angles) {
    for (int id = 0; id < 15; ++id) {
        const double q = manual_to_deg(id, angles[id]);
        if (!(q >= manual_joints[id].min_deg && q <= manual_joints[id].max_deg))
            return false;
    }
    return true;
}
std::optional<Waist> waist_pose(const std::array<double, 29> &q) {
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
double waist_error(const Waist &target, const std::array<double, 29> &q) {
    double error = 0;
    for (int k = 0; k < 3; ++k)
        error = std::max(error, std::abs(target[k] - q[12+k]));
    return error;
}
const char *gait_issue(const GaitState &s) {
    if (!s.known || (s.ai && s.fsm < 0))
        return "mode_unknown";
    if (!s.ai || s.fsm != 501)
        return "fsm_changed";
    return !s.odometry ? "odometry_unavailable" : "gait_lost";
}
bool stationary(const Reading &r) {
    if (!r.joint_data)
        return false;
    for (auto v : r.joint_data->dq)
        if (!(std::abs(v) < .15))
            return false;
    return true;
}
// The watchdog sees the latest sensor sample before the next control tick
// validates it. Check both observations before transferring a live writer.
bool arm_hold(const Frame &frame, const Arm &command, double tolerance = hold_error_limit) {
    return valid_arm(frame.q) && distance(command, frame.q) <= tolerance &&
           std::all_of(frame.dq.begin(), frame.dq.end(), [](double v) { return std::abs(v) <= hold_speed_limit; });
}
// The status endpoint and the direct mode request must agree. FSM 4 is the
// first point at which the next command can enable gait balancing.
const char *stand_issue(const Reading &r, const GaitState &g) {
    if (!has_attitude(r))
        return "feedback_unavailable";
    if (g.ai && g.fsm == 4 && !level_for_balance(r, g.fsm))
        return "stand_not_level";
    if (!g.odometry)
        return "odometry_unavailable";
    if (!g.still || !stationary(r))
        return "not_stationary";
    return nullptr;
}
} // namespace

// Shared by grant, pose and every incoming model chunk. A mobile SDK
// session owns the waist, whereas upper on the same SDK owns only the arms.
// Full control keeps the low-level leg/waist writer at the manual cursor.
bool Control::manual_upper_ready(const GaitState &g, double t) const {
    if (!manual_ || mode_ != "manual" || !manual_->upper_mode() || !g.known || g.switching ||
        manual_->entering || manual_->handoff_active() || manual_->releasing || release_sdk_ ||
        std::isfinite(manual_->gait_pause) ||
        !fresh(t, manual_->refreshed, lease_seconds) || !ready(t) || !frame_->joints ||
        !fresh(t, frame_->stamp, .1) || !active(t) || source_ != "manual")
        return false;
    const auto &m = *manual_;
    if (m.sdk)
        return !g.low && g.ready && g.sdk_authority && m.weight >= 1 &&
               (m.mode == "upper" || (m.mode == "mobile" && m.waist));
    return activated_ && runtime_ready_ && g.low && (m.mode == "upper" || m.mode == "full");
}

std::string Control::mode_progress(const GaitState &g) const {
    if (manual_ && manual_->handoff_active())
        return "handoff_smoothing";
    if (!manual_ || !manual_->entering || manual_->submitted)
        return g.reason;
    if (!manual_->heartbeat)
        return "handoff_wait_lease";
    if (manual_->settling_hold)
        return "hold_settling";
    return manual_->sdk ? "arm_release" : "handoff_wait_still";
}

// Sport deliberately has no arm writer after its SDK weight fades out.
// Its readiness still requires live feedback and vendor gait authority.
bool Control::manual_sport_ready(const GaitState &g, double t) const {
    return mode_ == "manual" && manual_ && manual_->mode == "sport" && manual_->sdk &&
           !manual_->entering && !manual_->releasing && !manual_->handoff_active() &&
           !release_sdk_ && manual_->weight == 0 && !std::isfinite(manual_->gait_pause) &&
           g.known && !g.low && !g.switching && g.sdk_authority && g.ready &&
           fresh(t, manual_->refreshed, lease_seconds) && ready(t) && frame_->joints &&
           fresh(t, frame_->stamp, .10);
}

bool Control::manual_motion_idle() const {
    if (!manual_)
        return false;
    const auto &m = *manual_;
    if (m.vision || m.vla || m.positioning || m.head_follow || m.jog_open ||
        m.ai_busy() || std::isfinite(m.arm_deadline) || m.handoff_active())
        return false;
    for (int id = m.mode == "full" ? 0 : 15; id < (m.fingers ? 41 : 29); ++id)
        if (std::abs(m.cursor[id] - m.goal[id]) > 1.e-6)
            return false;
    return true;
}

// Only a deliberate mode selection may transfer a quiet manual lease.
// Use the same stationary observation window as manual retake. A fresh
// keepalive is still required from the new owner for any hardware handoff.
bool Control::mode_transfer_ready(const GaitState &g, double t, const Reading *latest) const {
    if (!independent_ || !stop_only_ || simulation_ || emergency_latched_ || fatal_ || restart_ ||
        !manual_motion_idle() || !std::isfinite(retake_still_since_) || t - retake_still_since_ < .5 ||
        g.moving || g.jogging || (!g.low && !g.still) || activation_requested_ || following_ ||
        target_ || path_ || playback_ || preset_ || !ready(t) || !fresh(t, frame_->stamp, .09) ||
        sample_ <= manual_->transfer_barrier())
        return false;
    // Both live status endpoints and the grant see the 250 Hz observation,
    // which may be newer than the last completed 30 Hz writer frame.
    if (latest && (!fresh(t, latest->body.stamp, .09) || !latest->body.joints ||
                   !stationary(*latest) || (!g.low && !within_tilt(*latest, .14))))
        return false;
    if (manual_sport_ready(g, t))
        return true;
    if (!manual_upper_ready(g, t) || !arm_hold(*frame_, sent_) ||
        (latest && !arm_hold(latest->body, sent_)))
        return false;
    // Only advertise a transfer if the torso and leg targets that the
    // current writer already owns can also be handed over without a jump.
    const auto &m = *manual_;
    const int first = m.mode == "full" || m.lower_hold ? 0 : m.waist ? 12 : 15;
    for (int id = first; id < 15; ++id) {
        const double target = first == 12 ? (*m.waist)[id-12] : m.cursor[id];
        if (!(std::abs(target - (*frame_->joints)[id]) <= hold_error_limit &&
              (!latest || std::abs(target - (*latest->body.joints)[id]) <= hold_error_limit)))
            return false;
    }
    return true;
}

void Control::isolate_fingers(std::uint16_t mask, std::optional<double> error) {
    if (!(mask & ~finger_faults_))
        return;
    if (!finger_faults_)
        finger_error_ = error;
    finger_faults_ |= mask;
    if (!manual_ || manual_->entering || manual_->releasing)
        return;
    auto &m = *manual_;
    const bool headset_hold = m.vision && error && m.fingers && measured_hands_;
    const bool plan = m.vla || m.positioning;
    finger_paused_vla_ |= m.vla;
    if (m.vision) {
        pause_headset();
        // DDS sends stop bits only with a hand packet. On a new tracking
        // fault, replace the revoked goals with a measured hold. An existing
        // bridge isolation alone must not enable hand writes.
        m.holding_fingers = m.fingers = headset_hold;
    } else if (plan) {
        cancel_upper_plan(true);
    } else if (manual_hold_) {
        // Discard stale hand repeats, never the SDK arm/waist writer.
        manual_hold_();
    }
    m.positioned = false;
    m.written = m.vla_revision = sample_;
    // Manual moves by other healthy fingers remain independent. The arms
    // keep their last published setpoints, not new or unexecuted goals.
    std::copy_n(m.cursor.begin() + 15, 14, m.goal.begin() + 15);
    if (m.fingers && measured_hands_)
        for (int k = 0; k < 12; ++k)
            if (headset_hold || (finger_faults_ & (1u << k)))
                m.goal[29+k] = m.cursor[29+k] = (*measured_hands_)[k/6][k%6];
}

void Control::cancel_upper_plan(bool hold) {
    if (!manual_ || (!manual_->vla && !manual_->positioning))
        return;
    auto &m = *manual_;
    // Stop interpolation at the last published command. Do not chase the
    // last prediction, reset the SDK weight or change the waist anchor.
    m.goal = m.cursor;
    m.holding_fingers = m.fingers = hold && m.fingers && measured_hands_.has_value();
    if (m.holding_fingers)
        for (int k = 0; k < 12; ++k)
            m.cursor[k + 29] = m.goal[k + 29] = (*measured_hands_)[k / 6][k % 6];
    m.vla = m.positioning = m.resetting_hands = false;
    m.vla_revision = m.written = sample_;
    m.vla_deadline = m.settled_since = -INFINITY;
    playback_.reset();
    if (hold && manual_hold_)
        manual_hold_();
    else if (revoke_)
        revoke_();
}

void Control::abort_entry(double now, const std::string &reason) {
    const bool settling = paused_hold_ && activated_ && active(now);
    change("vision", reason, now);
    api_support_ = activated_ && !settling;
    if (settling && mode_ == "vision") {
        // Do not advance the ramp or replay a trajectory after cancellation.
        hold_ = sent_;
        interrupted_support_ = published_support_;
        // A new explicit request after reconnect may retry this same pause.
        // Any intervening mode change invalidates the exception.
        paused_hold_ = true;
    }
}

void Control::leave_manual(double now, const char *reason) {
    if (!manual_)
        return;
    const bool aligning = manual_->handoff_active();
    manual_->alignment.reset();
    pause_headset();
    if (manual_->ai_busy())
        manual_->ai_state = "cancelled";
    if (manual_->entering) {
        return abort_entry(now, reason);
    }
    if (manual_->sdk && manual_->weight > 0 && !manual_->releasing) {
        cancel_upper_plan();
        // Only a deliberate exit may reposition the arms. Never run a
        // return trajectory on an e-stop, sensor fault or lost lease.
        const std::string why(reason);
        if ((why == "manual_exit" || why == "manual_stopped") && frame_ &&
            fresh(now, frame_->stamp, .10) && gait_ && gait_->status().sdk_authority) {
            auto &m = *manual_;
            // GCC 9 on PC2 rejects zero-argument emplace for this nested aggregate.
            auto &h = m.handover.emplace(Manual::Handover{});
            h.weight = m.weight;
            h.origin = m.weight == 1 && active(now) && valid_arm(sent_) &&
                       distance(sent_, frame_->q) <= .108 ? sent_ : frame_->q;
            // A generic stop can cancel control from any client. It can
            // ease the blend but must never initiate a new return motion.
            h.target = why == "manual_exit" && m.weight == 1 && m.gait_arms && valid_arm(*m.gait_arms) ?
                       *m.gait_arms : h.origin;
            h.duration = 1.5 * distance(h.origin, h.target) / release_speed;
            if (h.duration > 0)
                h.duration = std::max(h.duration, .8);
            std::copy(h.origin.begin(), h.origin.end(), m.cursor.begin()+15);
            m.goal = m.cursor;
        }
        // A lease or tracking loss cancels the frozen trajectory immediately.
        // Use the normal fast fade without a first-tick jump to measurement.
        manual_->cancelled_alignment = aligning && !manual_->handover;
        manual_->releasing = true;
        manual_->fingers = false;
        gait_->stop();
        reason_ = reason;
        history_.clear();
        epoch_ = epoch_ % max_id + 1;
        if (revoke_)
            revoke_();
        return;
    }
    const bool low = !manual_->sdk;
    change("vision", reason, now);
    if (aligning && low && ready(now) && active(now) && arm_hold(*frame_, sent_))
        hold_ = sent_;
    api_support_ = low;
}

// Only axes shared by two live writers have a command to carry across.
// Newly claimed joints start at feedback, as does a fresh SDK weight ramp.
// A low -> gait transition separately retains its existing support target.
bool Control::prepare_alignment(Manual &next, const Reading &reading, double t) const {
    if (!manual_ || !manual_->upper_mode())
        return true;
    const auto &old = *manual_;
    const bool holding_lower = !old.sdk && (old.mode == "full" || old.lower_hold);
    if (holding_lower && next.mode != "full") {
        // Dropping out.lower here would ask the DDS driver to latch a
        // different measured pose in a single tick. Carry the fixed
        // command, never a pending goal or a new lower-body grant.
        for (int id = 0; id < 15; ++id) {
            if (!(std::abs(old.cursor[id] - (*reading.body.joints)[id]) <= hold_error_limit &&
                  std::abs(old.cursor[id] - (*frame_->joints)[id]) <= hold_error_limit))
                return false;
            next.cursor[id] = next.goal[id] = old.cursor[id];
            next.aligned[id] = old.aligned[id];
        }
        next.lower_hold = true;
    }
    // A pending low-to-gait handoff keeps its original arm hold and
    // gravity-settling path until the writer has been disarmed.
    if (next.entering && !next.sdk)
        return true;
    if (!active(t) || source_ != "manual" || old.handoff_active() || (old.sdk && old.weight < 1) ||
        !arm_hold(*frame_, sent_) || !arm_hold(reading.body, sent_) || !stationary(reading))
        return false;
    Manual::Alignment a;
    if (holding_lower && next.mode == "full")
        a.first = 0;
    else if (old.sdk && old.waist && next.waist)
        a.first = 12;
    const auto &q = *reading.body.joints;
    const auto &cached = *frame_->joints;
    if ((a.first == 0 && (!lower_in_range(q) || !lower_in_range(cached))) ||
        (a.first == 12 && (!waist_pose(q) || !waist_pose(cached))))
        return false;
    bool changed = false;
    for (int id = a.first; id < 29; ++id) {
        const double origin = id >= 15 ? sent_[id-15] : old.sdk ? (*old.waist)[id-12] : old.cursor[id];
        const double measured = id >= 15 ? reading.body.q[id-15] : q[id];
        if (!(std::abs(origin - measured) <= hold_error_limit &&
              std::abs(origin - cached[id]) <= hold_error_limit &&
              std::abs(origin - q[id]) <= hold_error_limit))
            return false;
        const bool align = !old.aligned[id] && std::abs(measured - origin) > alignment_deadband;
        a.origin[id] = next.cursor[id] = next.goal[id] = origin;
        if (id < 15 && old.sdk)
            (*next.waist)[id-12] = origin;
        a.target[id] = align ? measured : origin;
        next.aligned[id] = old.aligned[id] || align;
        changed |= align;
    }
    if (changed)
        next.alignment = a;
    return true;
}

void Control::advance_alignment(Manual &m, double dt) {
    auto &a = *m.alignment;
    // Even if a heartbeat preceded this first tick, publish the exact old
    // target once. Never catch up after an inhibited or delayed writer tick.
    if (!m.heartbeat)
        return;
    if (a.started)
        a.elapsed = std::min(alignment_duration, a.elapsed + dt);
    a.started = true;
    const double u = ease(a.elapsed / alignment_duration);
    for (int id = a.first; id < 29; ++id) {
        const double q = a.origin[id] + u * (a.target[id] - a.origin[id]);
        m.cursor[id] = m.goal[id] = q;
        if (m.sdk && id < 15)
            (*m.waist)[id-12] = q;
    }
}

// Keep full SDK support while returning to the actual pre-claim stance.
// Following measured q every tick would remove the restoring torque before
// the factory controller takes over. Time is advanced only by bounded ticks.
void Control::advance_release(Manual &m, double dt) {
    auto &h = *m.handover;
    const auto gait = gait_->status();
    const bool still = gait.ready && gait.still && !gait.moving;
    double speed = 0, lag = 0;
    for (int i = 0; i < 14; ++i) {
        speed = std::max(speed, std::abs(frame_->dq[i]));
        lag = std::max(lag, std::abs(m.cursor[15+i] - frame_->q[i]));
    }
    if (!h.blending) {
        const bool advancing = still && lag <= .085 && speed < .50;
        if (advancing)
            h.elapsed = std::min(h.duration, h.elapsed + dt);
        const double u = h.duration > 0 ? ease(h.elapsed / h.duration) : 1.;
        for (int i = 0; i < 14; ++i)
            m.cursor[i+15] = m.goal[i+15] = h.origin[i] + (h.target[i] - h.origin[i]) * u;
        h.settled = still && h.elapsed >= h.duration && speed <= hold_speed_limit && lag <= .085 ?
                    h.settled + dt : 0.;
        h.stalled = advancing && (h.elapsed < h.duration || h.settled > 0) ? 0. : h.stalled + dt;
        // Do not chase a blocked joint or replay a postponed return when
        // walking resumes. Transfer support from the last bounded command.
        if (h.settled >= .25 || h.stalled >= 1.5)
            h.blending = true;
        return;
    }
    // Slow the fade on a speed transient. Once factory control dominates,
    // keep the SDK target inside the measured trajectory's tracking window.
    h.fade = std::min(release_blend, h.fade + dt * std::clamp((.60 - speed) / .25, .1, 1.));
    m.weight = h.weight * (1. - ease(h.fade / release_blend));
    for (int i = 0; i < 14; ++i)
        m.cursor[15+i] = m.goal[15+i] =
            std::clamp(m.cursor[15+i], frame_->q[i] - .08, frame_->q[i] + .08);
}

void Control::shutdown_manual(double now, const Writer &emit) {
    if (gait_)
        gait_->stop();
    if (manual_)
        change("stopped", "shutdown", now);
    if (release_sdk_ && ready(now))
        manual_step(now, emit);
}

void Control::manual_watchdog(double now, Device &device, const Reading *reading) {
    // The bridge also latches stops. A PC2 restart or a retake cannot turn
    // an already isolated joint back into a writable position channel.
    bridge_stopped_ = 0;
    bridge_stamp_ = -INFINITY;
    if (reading && reading->hands_valid(now) && reading->finger_stop_supported()) {
        bridge_stamp_ = std::min(reading->hand_stamp[0], reading->hand_stamp[1]);
        for (int k = 0; k < 12; ++k)
            if (reading->finger_data[k/6]->reserve[k%6][1] == 1)
                bridge_stopped_ |= 1u << k;
        isolate_fingers(bridge_stopped_, std::nullopt);
    }
    gait_ = device.gait();
    if (!gait_)
        return;
    const auto state = gait_->status();
    // A single good status read is insufficient after a feedback fault.
    // Include samples between HTTP polls and require a stationary interval.
    if (!reading || !reading->body.joints || !fresh(now, reading->body.stamp, .09) ||
        !ready(now) || !stationary(*reading) || state.moving || state.switching ||
        !state.known || (!state.low && !(state.ready && state.still && within_tilt(*reading, .14)))) {
        retake_still_since_ = -INFINITY;
    } else if (!std::isfinite(retake_still_since_)) {
        retake_still_since_ = now;
    }
    if (activated_ && state.known && !state.low) {
        // Never send a low-level hold while sport owns the legs.
        device.disarm_low();
        activated_ = runtime_ready_ = false;
        last_ = -INFINITY;
        fault("low_authority_lost", now, true);
        return;
    }
    if (!manual_)
        return;
    check_tracking(now, reading);
    if (manual_->sdk && !state.sdk_authority) {
        // Loss of authority precludes *any* positive SDK weight, including
        // an alignment, an ordinary fade or the first tick of an abort.
        gait_issue_ = gait_issue(state);
        change("vision", "gait_lost", now);
        return;
    }
    if (manual_->handoff_active()) {
        // The new owner must keep renewing during the entire alignment.
        // Never resume a cancelled segment on later feedback recovery.
        if (!fresh(now, manual_->refreshed, lease_seconds))
            return leave_manual(now, "manual_expired");
        if (!reading || !reading->body.joints || !fresh(now, reading->body.stamp, .09) ||
            !stationary(*reading) || !arm_hold(reading->body, sent_) ||
            state.moving || state.jogging || state.switching || !state.known ||
            (manual_->sdk ? !state.ready || !state.still : !state.low))
            return leave_manual(now, "handoff_interrupted");
    }
    if (manual_->entering) {
        advance_handoff(now, device, reading);
        return;
    }
    if (!manual_->sdk && (!state.known || !state.low)) {
        leave_manual(now, "low_authority_lost");
        return;
    }
    if (manual_->releasing)
        return;
    if (manual_->fingers && measured_hands_) {
        // Check all 12 axes before advancing *any* target or repeating a
        // trajectory. One bad channel must not call leave_manual().
        std::uint16_t faults = 0;
        double worst = 0;
        for (int k = 0; k < 12; ++k) {
            if (manual_->skipped[k] || (finger_faults_ & (1u << k)))
                continue;
            const double gap = std::abs(manual_->cursor[k+29] - measured_hands_->at(k/6)[k%6]);
            if (gap > finger_tracking_limit) {
                faults |= 1u << k;
                worst = std::max(worst, gap);
            }
        }
        isolate_fingers(faults, worst);
    }
    if (manual_->vla && (now >= manual_->vla_deadline || !measured_hands_))
        cancel_upper_plan(true);
    if (manual_->positioning && (!measured_hands_ ||
        state.moving || !reading || (manual_->sdk && (!state.still || !within_tilt(*reading, .14))))) {
        cancel_upper_plan();
        reason_ = "pose_interrupted";
    } else if (manual_->positioning && now >= manual_->vla_deadline) {
        // The position deadline bounds the reset, not the operator's lease.
        manual_->pose_warning = true;
        cancel_upper_plan(true);
        reason_ = "manual_" + manual_->mode;
    }
    if (!fresh(now, manual_->refreshed, lease_seconds) || !ready(now)) {
        leave_manual(now, "manual_expired");
        return;
    }
    if (manual_->holding_fingers && !measured_hands_) {
        // Loss of idle finger feedback invalidates hand repeats only.
        manual_->holding_fingers = manual_->fingers = false;
        if (manual_hold_)
            manual_hold_();
        else if (revoke_)
            revoke_();
    }
    if (manual_->fingers && !measured_hands_) {
        leave_manual(now, "hand_feedback_expired");
        return;
    }
    bool waist_deviation = false;
    if (manual_->waist) {
        if (!reading || !reading->body.joints || !fresh(now, reading->body.stamp, .1) ||
            !waist_pose(*reading->body.joints))
            return fault("waist_feedback_invalid", now);
        const auto &q = *reading->body.joints;
        const double error = waist_error(*manual_->waist, q);
        waist_deviation = error > .08;
        if (error > .108) {
            feedback_issue_ = "waist_tracking_error";
            feedback_limit_ = .108;
            feedback_value_ = error;
            for (int k = 0; k < 3; ++k)
                if (std::abs((*manual_->waist)[k] - q[12+k]) == error)
                    feedback_joint_ = 12+k;
            return fault("waist_tracking_error", now);
        }
    }
    if (manual_->sdk && (!state.ready || waist_deviation)) {
        // Brake before the hard tracking bound or on interrupted navigation.
        // Keep a valid hold, discard queued targets and never resume a path.
        auto &m = *manual_;
        if (!std::isfinite(m.gait_pause)) {
            gait_issue_ = waist_deviation ? "waist_deviation" : gait_issue(state);
            cancel_upper_plan();
            if (m.vision)
                pause_headset();
            if (m.ai_busy())
                m.ai_state = "cancelled";
            m.gait_pause = now;
            gait_->stop();
            m.goal = m.cursor;
            m.jog_open = false;
            if (revoke_)
                revoke_();
        }
        m.written = m.jog_sample = sample_;
        if (!fresh(now, m.gait_pause, .35))
            leave_manual(now, "gait_lost");
        return;
    }
    if (std::isfinite(manual_->gait_pause)) {
        manual_->gait_pause = -INFINITY;
        manual_->written = manual_->jog_sample = sample_;
        gait_issue_ = nullptr;
    }
    if (manual_->locomotion() && (manual_->mode == "sport" ? manual_->weight == 0 : active(now)) &&
        fresh(now, frame_->stamp, .1))
        gait_->renew();
}

void Control::advance_handoff(double t, Device &device, const Reading *reading) {
    auto &m = *manual_;
    const auto state = gait_->status();
    const bool regular = m.locomotion();
    const auto abort = [&](const std::string &why) {
        abort_entry(t, why);
    };
    if (!fresh(t, m.refreshed, lease_seconds))
        return abort("transition_lease_lost");
    if (t >= m.deadline)
        return abort("transition_timeout");
    if (!reading || !reading->body.joints || !fresh(t, reading->body.stamp, .10) ||
        !ready(t) || !fresh(t, frame_->stamp, .10))
        return abort("transition_feedback_lost");
    if (regular && !has_attitude(*reading))
        return abort("transition_feedback_lost");
    // The active handoff's abnormal tilt stop also covers loss of support
    // before the first locked-standing reply is observed.
    if (regular && !within_tilt(*reading, .25))
        return abort("unsafe_posture");
    // A previously good low-level hold can drift before the first heartbeat.
    if (paused_hold_ && activated_ && (!arm_hold(reading->body, sent_) || !arm_hold(*frame_, sent_)))
        m.settling_hold = true;
    if (m.settling_hold) {
        // Never rebase a sagging arm to its measured angle to fake a good
        // hold. Maintain the last command and let normal gravity support ramp
        // in. Require the original hold tolerance before releasing any writer.
        if (!state.known || !state.low || state.switching || !activated_ || !active(t) ||
            !runtime_ready_ || state.moving || state.jogging || !valid_arm(reading->body.q) ||
            distance(sent_, reading->body.q) > manual_tracking_limit ||
            distance(sent_, frame_->q) > manual_tracking_limit ||
            t - since_ >= 4.)
            return abort("hold_unsettled");
        if (!m.heartbeat || published_support_ < 1. || !stationary(*reading) ||
            !arm_hold(reading->body, sent_) || !arm_hold(*frame_, sent_)) {
            m.settled_since = -INFINITY;
            return;
        }
        if (!std::isfinite(m.settled_since))
            m.settled_since = reading->body.stamp;
        if (reading->body.stamp - m.settled_since < .15)
            return;
        if (regular) {
            if (const char *issue = stand_issue(*reading, state))
                return abort(issue);
        } else {
            if (m.mode == "full" && !lower_in_range(*reading->body.joints))
                return abort("lower_out_of_range");
            std::copy_n(reading->body.joints->begin(), 15, m.goal.begin());
            m.cursor = m.goal;
            m.entering = false;
            m.written = sample_;
            reason_ = "manual_" + m.mode;
        }
        m.settling_hold = false;
        m.settled_since = -INFINITY;
        if (!regular) {
            paused_hold_ = false;
            return;
        }
    }
    if (!m.submitted) {
        // No service or mode change until the initiating client has received
        // its new epoch and returned a fresh heartbeat.
        if (!m.heartbeat)
            return;
        if (m.sdk) {
            if (!state.ready)
                return abort("transition_arm_release_failed");
            return; // manual_step fades to a confirmed zero-weight SDK frame.
        }
        if (!state.known || (m.initial_fsm < 0 ? !state.low : (!state.ai || state.fsm != m.initial_fsm)))
            return abort("transition_rejected");
        if ((regular || m.initial_fsm == 501) && !state.odometry)
            return abort("odometry_unavailable");
        if (!stationary(*reading) || ((regular || m.initial_fsm == 501) && !state.still))
            return; // no RPC or disarm until stationary
        if (activated_ && (!active(t) || !arm_hold(reading->body, sent_) || !arm_hold(*frame_, sent_)))
            return abort("hold_unsettled");
        if (activated_ && !device.disarm_low()) {
            fault("low_release_failed", t, true);
            return;
        }
        if (revoke_)
            revoke_();
        activated_ = left_standby_ = ever_ = runtime_ready_ = api_support_ = false;
        paused_hold_ = false;
        m.lower_hold = false;
        published_support_ = 0;
        last_ = -INFINITY;
        source_.clear();
        if (!gait_->transition(regular, m.initial_fsm))
            return abort("transition_rejected");
        m.submitted = true;
        return;
    }
    if (state.switching) {
        gait_->renew_transition(stationary(*reading), regular && level_for_balance(*reading, state.fsm));
        return;
    }
    if (!state.handoff_done)
        return abort(state.reason.empty() ? "transition_failed" : state.reason);
    if (!state.known || (regular ? (!state.ready || !state.still) : !state.low))
        return abort("transition_feedback_lost");
    if (regular && !level_for_balance(*reading, state.fsm))
        return abort("balance_not_stable");
    if (!stationary(*reading))
        return;
    if (!regular) {
        if (m.mode == "full" && !lower_in_range(*reading->body.joints))
            return abort("lower_out_of_range");
        // activate() is synchronous here. No prepare()/ReleaseMode is allowed.
        if (!request_activation(t) ||
            !activate(epoch_, t, [&] { return m.mode == "upper" ? device.activate_arms_only() : device.activate(); })) {
            if (manual_)
                abort("activation_unavailable");
            return;
        }
    }
    m.entering = m.submitted = false;
    m.sdk = regular;
    m.weight = 0;
    if (m.mode == "mobile") {
        m.gait_arms = reading->body.q;
        m.waist = waist_pose(*reading->body.joints);
        if (!m.waist)
            return abort("waist_feedback_invalid");
    }
    std::copy(reading->body.joints->begin(), reading->body.joints->end(), m.goal.begin());
    m.cursor = m.goal;
    m.written = sample_;
    reason_ = "manual_" + m.mode;
}

// Called only under the same lock as the standard arm writer and emergency stop.
bool Control::manual_step(double t, const Writer &emit) {
    Output out;
    out.epoch = epoch_;
    out.valid_until = frame_->stamp + .095;
    out.q = frame_->q;
    out.source = "manual";
    out.arm_sdk = true;
    if (release_sdk_) {
        // Weight zero also revokes SDK ownership on an emergency or a lost gait.
        if (emit && emit(out).result == Publication::sent)
            release_sdk_ = false;
        else
            fault("arm_sdk_release_failed", t);
        return false;
    }
    auto &m = *manual_;
    if (!frame_->joints || !emit || !fresh(t, frame_->stamp, .09)) {
        fault("manual_feedback_expired", t);
        return false;
    }
    if (m.entering && !activated_ && !m.sdk)
        return true; // No output on either channel during vendor RPCs.
    // Sport owns only the locomotion lease. Fade any previous arm SDK
    // claim to zero once, then leave the entire body to the vendor.
    if (m.mode == "sport" && !m.entering && !m.releasing && m.weight == 0) {
        last_ = -INFINITY;
        source_.clear();
        return true;
    }
    const double dt = std::isfinite(last_) ? std::clamp(t - last_, 0., .04) : 0.;
    if (m.handoff_active()) {
        if (!fresh(t, m.refreshed, lease_seconds) || !arm_hold(*frame_, sent_)) {
            leave_manual(t, "handoff_interrupted");
            return false;
        }
        for (int id = m.alignment->first; id < 15; ++id) {
            if (!(std::abs(m.cursor[id] - (*frame_->joints)[id]) <= hold_error_limit)) {
                fault("handoff_tracking_error", t);
                return false;
            }
        }
        advance_alignment(m, dt);
    }
    out.arm_sdk = m.sdk;
    if (m.sdk) {
        const bool paused = std::isfinite(m.gait_pause);
        const double delta = m.handoff_active() ? 0. : m.entering ? (m.heartbeat ? -dt : 0.) :
                             (m.releasing || m.mode == "sport") ? -dt : paused ? 0. : dt;
        if (m.handover)
            advance_release(m, dt);
        else
            m.weight = std::clamp(m.weight + delta, 0., 1.);
        out.arm_weight = m.weight;
        if (m.waist && m.weight > 0) {
            // Keep the waist fixed during the return, then ease away the
            // residual position error together with the SDK weight.
            // A deliberate SDK fade keeps its bounded target instead of
            // dropping straight to the latest reading on the first tick.
            const bool follow = m.releasing && !m.handover && !m.cancelled_alignment;
            out.waist = follow ? waist_pose(*frame_->joints) : m.waist;
            if (m.handover) {
                const auto measured = waist_pose(*frame_->joints);
                if (!measured) {
                    fault("waist_feedback_invalid", t);
                    return false;
                }
                const double u = ease(m.handover->fade / release_blend);
                for (int k = 0; k < 3; ++k)
                    (*out.waist)[k] += u * ((*measured)[k] - (*m.waist)[k]);
                const double error = waist_error(*out.waist, *frame_->joints);
                if (error > .108) {
                    feedback_issue_ = "waist_tracking_error";
                    feedback_value_ = error;
                    feedback_limit_ = .108;
                    for (int k = 0; k < 3; ++k)
                        if (std::abs((*out.waist)[k] - (*measured)[k]) == error)
                            feedback_joint_ = 12+k;
                    fault("waist_tracking_error", t);
                    return false;
                }
            }
            if (!out.waist) {
                fault("waist_feedback_invalid", t);
                return false;
            }
        }
    } else {
        ever_ = true;
        out.gravity_scale = paused_hold_ && !m.heartbeat ? published_support_ :
                            std::min(1., published_support_ + dt / 2.);
    }
    if (!m.entering && m.mode == "full")
        out.lower.emplace();
    if (std::isfinite(m.arm_deadline) && t + .004 >= m.arm_deadline) {
        std::copy_n(m.cursor.begin() + 15, 14, m.goal.begin() + 15);
        m.arm_deadline = -INFINITY;
    }
    if (m.vla && playback_) {
        if (t >= playback_->end) {
            playback_.reset();
            m.goal = m.cursor;
        } else {
            Output desired;
            desired.hands.emplace();
            sample_playback(desired, t);
            std::copy(desired.q.begin(), desired.q.end(), m.goal.begin() + 15);
            for (int i = 0; i < 12; ++i)
                m.goal[29+i] = (*desired.hands)[i/6][i%6];
        }
    }
    // Keep the last published posture when the IK solution ages out.
    // A new hand frame must never extend the previous solution.
    if (m.vision) {
        if (!fresh(t, m.vision_target, 2. / 30. - .004)) {
            m.goal = m.cursor;
            m.fingers = false;
        } else {
            out.valid_until = std::min(out.valid_until, m.vision_target + 2. / 30.);
        }
    }
    if (std::isfinite(m.arm_deadline))
        out.valid_until = std::min(out.valid_until, m.arm_deadline);
    out.finger_stops = finger_faults_;
    if (m.fingers && measured_hands_)
        out.hands = *measured_hands_;
    bool hands_settled = true;
    for (int id = out.lower ? 0 : 15; id < (out.hands ? 41 : 29); ++id) {
        auto &cursor = m.cursor[id];
        const double measured = id < 29 ? frame_->joints->at(id)
                                        : measured_hands_->at((id-29)/6)[(id-29)%6];
        if (m.handover || m.cancelled_alignment) {
            // Use the return setpoints or freeze the last alignment command.
            if (!(std::abs(cursor - measured) <= .108)) {
                feedback_issue_ = "manual_tracking_error";
                feedback_joint_ = id;
                feedback_value_ = std::abs(cursor - measured);
                feedback_limit_ = .108;
                fault("manual_tracking_error", t);
                return false;
            }
        } else if (m.releasing || (m.sdk && !m.entering && m.mode != "sport" && m.weight < 1) ||
            (id >= 29 && (m.skipped[id-29] || (finger_faults_ & (1u << (id-29)))))) {
            // The hand bridge takes six values at once. Keep isolated
            // channels at measured position even when VLA updates m.goal.
            cursor = m.goal[id] = measured;
        } else {
            const double step = manual_from_deg(id, manual_joints[id].speed_deg_s * dt);
            constexpr double tracking = manual_tracking_limit;
            if (id < 29 && std::abs(cursor - measured) > tracking) {
                feedback_issue_ = "manual_tracking_error";
                feedback_joint_ = id;
                feedback_value_ = std::abs(cursor - measured);
                feedback_limit_ = tracking;
                leave_manual(t, "manual_tracking_error");
                return false;
            }
            double increment = std::clamp(m.goal[id] - cursor, -step, step);
            if (m.positioning && id >= 29) {
                // An unresponsive encoder must not cause the commanded angle
                // to ramp all the way to the end of its travel. Never jump
                // backward to meet the soft bound if the hand drifts.
                const double error = std::abs(m.goal[id] - measured);
                const int k = id - 29;
                const bool close = error <= hand_tolerance;
                if (close || error <= m.hand_error[k] - .01) {
                    m.hand_error[k] = error;
                    m.hand_progress_at[k] = t;
                } else if (t - m.hand_progress_at[k] >= .65) {
                    // No progress despite fresh packets. Isolate this axis,
                    // not the whole manual session or the other 25 motors.
                    m.pose_warning = m.skipped[k] = true;
                    m.goal[id] = cursor = measured;
                    increment = 0.;
                }
                increment = std::clamp(increment, std::min(0., measured - reset_lead - cursor),
                                                  std::max(0., measured + reset_lead - cursor));
                hands_settled &= close && std::abs(m.goal[id] - cursor - increment) < 1.e-5;
            }
            if (m.positioning && id < 29 && !m.resetting_hands) {
                // Slow the ramp if an arm lags instead of accumulating
                // error until the independent .108 rad tracking stop fires.
                increment = std::clamp(increment, std::min(0., measured - .08 - cursor),
                                                  std::max(0., measured + .08 - cursor));
            }
            if (id < 29 && !m.handoff_active() && increment != 0.)
                m.aligned[id] = false;
            cursor += increment;
        }
        if (id < 15)
            (*out.lower)[id] = cursor;
        else if (id < 29)
            out.q[id-15] = cursor;
        else
            (*out.hands)[(id-29)/6][(id-29)%6] = cursor;
    }
    if (m.positioning && m.resetting_hands) {
        if (!hands_settled)
            m.settled_since = -INFINITY;
        else if (!std::isfinite(m.settled_since))
            m.settled_since = t;
        else if (t - m.settled_since >= .15) {
            m.resetting_hands = false;
            m.settled_since = -INFINITY;
            std::copy(coke_start.begin(), coke_start.end(), m.goal.begin() + 15);
        }
    } else if (m.positioning && measured_hands_) {
        bool close = true, finished = true;
        for (int id = 15; id < 41; ++id) {
            if (id >= 29 && m.skipped[id-29])
                continue;
            finished &= std::abs(m.goal[id] - m.cursor[id]) < 1.e-5;
            double q = id < 29 ? (*frame_->joints)[id] : (*measured_hands_)[(id-29)/6][(id-29)%6];
            close &= std::abs(m.goal[id] - q) <= (id < 29 ? hold_error_limit : hand_tolerance) &&
                     std::abs(m.goal[id] - m.cursor[id]) < 1.e-5;
            if (id < 29)
                close &= std::abs(frame_->dq[id-15]) <= hold_speed_limit;
        }
        if (finished && !std::isfinite(m.arm_finished_at))
            m.arm_finished_at = t;
        if (!close)
            m.settled_since = -INFINITY;
        else if (!std::isfinite(m.settled_since))
            m.settled_since = t;
        const bool stable = std::isfinite(m.settled_since) && t - m.settled_since >= .25;
        if (stable || (finished && t - m.arm_finished_at >= .8)) {
            m.positioning = false;
            m.pose_warning |= !stable;
            m.positioned = !m.pose_warning;
            if (m.positioned)
                model_reset_pending_ = model_pose_warning_ = false;
            m.written = sample_;
            reason_ = "manual_" + m.mode;
        }
    }
    if (m.lower_hold) {
        if (m.sdk || !activated_) {
            fault("low_authority_lost", t, true);
            return false;
        }
        auto &fixed = out.lower.emplace();
        for (int id = 0; id < 15; ++id) {
            if (!(std::abs(m.cursor[id] - (*frame_->joints)[id]) <= manual_tracking_limit)) {
                fault("manual_tracking_error", t);
                return false;
            }
            fixed[id] = m.cursor[id];
        }
    }
    if (emit(out).result != Publication::sent) {
        fault("manual_writer_failed", t);
        return false;
    }
    last_ = t;
    published_support_ = out.gravity_scale;
    source_ = "manual";
    sent_ = out.q;
    if (m.handoff_active() && m.alignment->elapsed >= alignment_duration) {
        m.alignment.reset();
        // Reject delayed motion requests based on observations taken before
        // the final successful write, on all command channels.
        m.aligned_at = m.written = m.vision_barrier = m.base_barrier = m.vla_revision = sample_;
    }
    if (m.sdk && !m.entering && m.weight < 1)
        m.written = sample_;
    if (m.mode == "sport" && !m.entering && !m.releasing && m.weight == 0) {
        m.waist.reset();
        m.aligned.fill(false);
        last_ = -INFINITY;
        source_.clear();
        if (revoke_)
            revoke_();
    } else if (m.entering && m.sdk && m.weight == 0) {
        // Low-level full-body control gets a fresh pose after the vendor
        // transition. Its waist must no longer track the SDK's old anchor.
        m.waist.reset();
        m.aligned.fill(false);
        m.sdk = false;
        last_ = -INFINITY;
        if (revoke_)
            revoke_();
    } else if (m.releasing && m.weight == 0) {
        const auto why = reason_;
        leave_manual(t, why.c_str());
        release_sdk_ = false;
    }
    return true;
}

Reply Control::manual(const std::string &a, const Json &b, double t, Device &device, const Reading *reading,
                      const std::optional<Hands> &pose_hands, bool headset) {
    expire(t);
    auto *gait = device.gait();
    gait_ = gait;
    if (!b.is_object())
        return rejected(400, "invalid_fields");
    auto mode = [&]() { return manual_ && !manual_->entering ? manual_->mode : "off"; };
    auto pending = [&]() { return manual_ && manual_->entering ? Json(manual_->mode) : Json(nullptr); };
    const auto ack = [&]() -> Reply {
        return {200, {{"accepted", true}, {"runtime_id", runtime_}, {"epoch", epoch_},
                      {"mode", mode()}, {"pending_mode", pending()}}};
    };
    if (a == "manual_stop" || a == "manual_estop") {
        if (!b.empty())
            return rejected(400, "invalid_fields");
        // Older companion apps send an unscoped Stop on disconnect. It
        // cannot release a later headset lease. Emergency stop stays global.
        if (a == "manual_stop" && manual_ && manual_->headset_owner)
            return rejected(409, "manual_owned");
        manual_stop_sample_ = sample_;
        if (gait)
            gait->stop();
        if (a == "manual_estop")
            stop("mac_stop", t);
        else if (manual_ && !manual_->releasing)
            leave_manual(t, "manual_stopped");
        return ack();
    }
    const auto g = gait ? gait->status() : GaitState{};
    const bool entering = manual_ && manual_->entering;
    const bool smoothing = manual_ && manual_->handoff_active();
    const bool switching = entering || smoothing || g.switching || release_sdk_ || (manual_ && manual_->releasing);
    const bool valid = ready(t) && fresh(t, frame_->stamp, .10) && frame_->joints && reading &&
                       fresh(t, reading->body.stamp, .10) && reading->body.joints;
    const bool hands = valid && measured_hands_ && reading->hands_valid(t);
    const bool stop_supported = hands && reading->finger_stop_supported();
    const bool waist_active = manual_ && manual_->sdk && manual_->waist && !switching &&
                               manual_->weight >= 1 && valid && active(t) && source_ == "manual" && g.sdk_authority;
    const bool sport_ready = valid && manual_sport_ready(g, t);
    const bool upper_ready = valid && manual_upper_ready(g, t);
    const bool armed = upper_ready || sport_ready;
    const bool vision_owner = manual_ && manual_->headset_owner && !manual_->releasing;
    const bool transfer_ready = valid && mode_transfer_ready(g, t, reading);
    const bool can_take_vision = vision_owner && transfer_ready;
    // Live alignment is informational only. It never gates a VLA grant.
    int pose_joint = -1;
    double worst = 0;
    bool pose_ready = !finger_faults_ && upper_ready && hands && pose_hands &&
                      !manual_->positioning && !manual_->pose_warning;
    if (upper_ready && hands && pose_hands &&
        a == "manual_status") {
        const auto &m = *manual_;
        for (int id = 15; id < 41; ++id) {
            const bool arm = id < 29;
            const double target = arm ? coke_start[id-15] : (*pose_hands)[(id-29)/6][(id-29)%6];
            const double measured = arm ? frame_->q[id-15] : (*measured_hands_)[(id-29)/6][(id-29)%6];
            const double tolerance = arm ? hold_error_limit : hand_tolerance;
            const double ratio = std::abs(target - measured) / tolerance;
            if (!arm && m.skipped[id-29])
                continue;
            if (ratio > worst && !(m.positioning && m.resetting_hands && arm)) {
                worst = ratio;
                pose_joint = id;
            }
            pose_ready &= ratio <= 1. && (!arm || std::abs(frame_->dq[id-15]) <= hold_speed_limit);
            if (arm || m.fingers)
                pose_ready &= std::abs(m.goal[id] - target) <= tolerance &&
                              std::abs(m.cursor[id] - m.goal[id]) < 1.e-5;
        }
    }
    // Ownership may change, but retake must not enable a new hardware
    // controller, start walking, or implicitly enter whole-body control.
    const std::string retake_mode = manual_ ? manual_->mode :
        g.low ? "upper" : (last_manual_mode_ == "mobile" || last_manual_mode_ == "upper" || last_manual_mode_ == "sport")
            ? last_manual_mode_ : "";
    const auto retake_issue = [&]() -> const char * {
        if (!gait || simulation_ || !stop_only_)
            return "retake_unsupported";
        if (emergency_latched_ || emergency())
            return "retake_emergency";
        // Cross-device takeover must specify the desired mode, including any
        // required support confirmation. A generic retake cannot substitute.
        if (vision_owner)
            return "manual_owned";
        if (fatal_ || restart_ || (mode_ == "stopped" &&
            (last_manual_mode_.empty() || activated_ || ever_ ||
             (reason_ != "invalid_feedback" && reason_ != "waist_tracking_error" &&
              reason_ != "waist_feedback_invalid" && reason_ != "manual_feedback_expired" &&
              reason_ != "feedback_timeout"))))
            return "retake_fault";
        if (switching || g.moving || activation_requested_ || following_ || target_ ||
            (manual_ && !manual_motion_idle()) ||
            playback_ || path_ || preset_ || (manual_ && (!armed || !fresh(t, manual_->refreshed, lease_seconds))))
            return "retake_busy";
        if (!valid || !g.known || !stationary(*reading) || !std::isfinite(retake_still_since_) ||
            t - retake_still_since_ < .5 || !fresh(t, reading->body.stamp, .09))
            return "retake_unstable";
        if (g.low) {
            if (!activated_ || (!manual_ && !held(t)) || (manual_ && manual_->sdk))
                return "retake_mode_required";
            if (retake_mode == "full" && !lower_in_range(*reading->body.joints))
                return "retake_unstable";
        } else if (activated_ || left_standby_ || !g.ready || !g.still ||
                   !within_tilt(*reading, .14) || !waist_pose(*reading->body.joints)) {
            return "retake_unstable";
        }
        return nullptr;
    };
    if (a == "manual_status") {
        Json faults = Json::array();
        for (int k = 0; k < 12; ++k)
            if (finger_faults_ & (1u << k))
                faults.push_back(k + 29);
        Json skipped = Json::array();
        if (manual_)
            for (int i = 0; i < 12; ++i)
                if (manual_->skipped[i])
                    skipped.push_back(i + 29);
        Json joints = Json::array();
        for (int id = 0; id < int(manual_joints.size()); ++id) {
            const auto &j = manual_joints[id];
            const bool available = id < 29 ? valid : hands;
            const bool isolated = id >= 29 && (finger_faults_ & (1u << (id-29)));
            const bool controlled = manual_ && manual_->upper_mode() && !entering && !isolated && (id < 29 || stop_supported) &&
                                    (id >= 15 || manual_->mode == "full");
            Json q = nullptr, goal = nullptr;
            if (available) {
                const auto value = id < 29 ? frame_->joints->at(id)
                                           : measured_hands_->at((id-29)/6)[(id-29)%6];
                q = manual_to_deg(id, value);
                if (controlled && (id < 29 || manual_->fingers))
                    goal = manual_to_deg(id, manual_->goal[id]);
                else if (waist_active && id >= 12 && id <= 14)
                    goal = manual_to_deg(id, (*manual_->waist)[id-12]);
            }
            joints.push_back({{"id", id}, {"key", j.key}, {"label", j.label}, {"group", j.group},
                              {"min_deg", j.min_deg}, {"max_deg", j.max_deg}, {"speed_deg_s", j.speed_deg_s},
                              {"actual_deg", q}, {"target_deg", goal},
                              {"writable", available && armed && controlled && !manual_->vla &&
                                   !manual_->vision && !manual_->head_follow && !manual_->positioning}});
        }
        const char *issue = valid && g.known ? stand_issue(*reading, g) : "feedback_unavailable";
        const char *blocked = retake_issue();
        const auto progress = mode_progress(g);
        return {200, {{"runtime_id", runtime_}, {"epoch", epoch_}, {"sample", sample_},
                      {"arm_target_supported", true}, {"sport_supported", true}, {"head_follow", manual_ && manual_->head_follow},
                      {"vision_following", following()}, {"deepseek_available", deepseek_enabled_},
                      {"deepseek_pending", manual_ && manual_->ai_state == "pending"},
                      {"deepseek_state", manual_ ? manual_->ai_state : "idle"}, {"travel_m", g.travel_m},
                      {"direct_modes", true}, {"standby_ready", !issue}, {"preflight", issue ? issue : "ready"},
                      {"mode_control_v2", independent_ && stop_only_ && !simulation_ && gait},
                      {"vision_owns_mode", vision_owner}, {"can_takeover_vision", can_take_vision},
                      {"speed_control", true}, {"max_speed_m_s", Gait::max_speed_m_s},
                      {"max_turn_deg_s", Gait::max_turn_deg_s},
                      {"retake_available", !blocked}, {"retake_reason", blocked ? blocked : "ready"},
                      {"retake_mode", retake_mode.empty() ? Json(nullptr) : Json(retake_mode)},
                      {"locked_stance", valid && g.ai && g.fsm == 4 && locked_stance(*reading)},
                      {"roll_deg", valid && reading->body.rpy ? Json(manual_to_deg(0, (*reading->body.rpy)[0])) : Json(nullptr)},
                      {"pitch_deg", valid && reading->body.rpy ? Json(manual_to_deg(0, (*reading->body.rpy)[1])) : Json(nullptr)},
                      {"mode", mode()}, {"pending_mode", pending()}, {"authority", mode_},
                      {"waist_hold", waist_active},
                      {"finger_stop_supported", stop_supported},
                      {"smooth_exit_supported", true},
                      {"release_phase", manual_ && manual_->handover ?
                            Json(manual_->handover->blending ? "blend" :
                                 manual_->handover->elapsed >= manual_->handover->duration ? "settle" : "align") :
                            Json(nullptr)},
                      {"release_weight", manual_ && manual_->handover ? Json(manual_->weight) : Json(nullptr)},
                      {"finger_faults", std::move(faults)},
                      {"finger_fault_value", finger_error_ ? Json(*finger_error_) : Json(nullptr)},
                      {"finger_fault_limit", finger_tracking_limit},
                      {"finger_fault_paused_vla", finger_paused_vla_},
                      {"upper_supported", gait && stop_only_ && !simulation_},
                      {"upper_ready", upper_ready},
                      {"vla_supported", gait && stop_only_ && !simulation_},
                      {"vla_enabled", manual_ && manual_->vla},
                      {"vla_active", manual_ && manual_->vla && playback_ && t < playback_->end},
                      {"model_positioning", manual_ && manual_->positioning},
                      {"model_positioned", manual_ && manual_->positioned},
                      {"model_pose_ready", pose_ready},
                      {"model_pose_warning", manual_ && manual_->pose_warning},
                      {"model_pose_skipped", std::move(skipped)},
                      {"model_pose_phase", manual_ && manual_->positioning ?
                          Json(manual_->resetting_hands ? "hands" :
                               std::isfinite(manual_->settled_since) ? "settling" : "arms") : Json(nullptr)},
                      {"model_pose_joint", pose_joint >= 0 && worst > 1. ? Json(pose_joint) : Json(nullptr)},
                      {"waist_error_deg", waist_active ? Json(waist_error(*manual_->waist, *frame_->joints) *
                                                            manual_detail::degrees_per_rad) : Json(nullptr)},
                      {"gait_issue", gait_issue_ ? Json(gait_issue_) : Json(nullptr)},
                      {"feedback_issue", feedback_issue_ ? Json(feedback_issue_) : Json(nullptr)},
                      {"feedback_joint", feedback_joint_ >= 0 ? Json(feedback_joint_) : Json(nullptr)},
                      {"feedback_value", feedback_issue_ ? Json(feedback_value_) : Json(nullptr)},
                      {"feedback_limit", feedback_issue_ ? Json(feedback_limit_) : Json(nullptr)},
                      {"reason", reason_}, {"locked", mode_ == "stopped"}, {"ready", armed},
                      {"low_active", activated_}, {"low_level", g.known && g.low}, {"hardware_known", g.known}, {"fsm", g.fsm},
                      {"mobile_ready", g.ready && !activated_}, {"gait_reason", progress},
                      {"moving", g.moving}, {"switching", switching}, {"remaining_m", g.remaining_m},
                      {"jog_supported", true}, {"jogging", g.jogging}, {"remaining_lateral_m", g.remaining_lateral_m},
                      {"x_m", g.odometry ? Json(g.x_m) : Json(nullptr)}, {"y_m", g.odometry ? Json(g.y_m) : Json(nullptr)},
                      {"yaw_deg", g.odometry ? Json(g.yaw_deg) : Json(nullptr)},
                      {"remaining_deg", g.remaining_deg}, {"lease_ms", int(lease_seconds*1000)},
                      {"joints", std::move(joints)}}};
    }
    if (!gait || simulation_ || !stop_only_)
        return rejected(409, "manual_unavailable");
    const bool retake = a == "manual_retake";
    if (retake) {
        if (const char *issue = retake_issue())
            return rejected(409, issue);
    } else if (mode_ == "stopped" || fatal_ || restart_)
        return rejected(409, "locked");
    if (!b.contains("runtime_id") || !positive_id(b["runtime_id"]) ||
        !b.contains("epoch") || !positive_id(b["epoch"]) ||
        !b.contains("sample") || !positive_id(b["sample"]) ||
        !b.contains("client") || !b["client"].is_string())
        return rejected(400, "invalid_fields");
    auto client = b["client"].get<std::string>();
    if (client.size() != 32 || client.find_first_not_of("0123456789abcdef") != std::string::npos)
        return rejected(400, "invalid_client");
    if (b["runtime_id"] != runtime_ || b["epoch"] != epoch_)
        return rejected(409, "stale_epoch");
    const bool servicing = (entering || smoothing || (manual_ && manual_->sdk && g.sdk_authority)) &&
                           (a == "manual_keepalive" ||
                           (a == "manual_mode" && b.contains("mode") && b["mode"] == "off"));
    if (switching && !servicing)
        return rejected(409, "switching");
    const bool transfer = a == "manual_mode" && b.contains("takeover") && b.at("takeover") == true;
    if (transfer) {
        // Never allow two API clients to use this path to displace one another.
        if (!manual_ || manual_->headset_owner == headset || !b.contains("direct") || b.at("direct") != true ||
            !b.contains("mode") || (b.at("mode") != "upper" && b.at("mode") != "mobile" &&
                                    b.at("mode") != "full" && b.at("mode") != "sport"))
            return rejected(409, "manual_owned");
        if (!valid || !fresh(t, reading->body.stamp, .09))
            return rejected(409, "feedback_unavailable");
        if (g.moving || g.jogging || !stationary(*reading) || (!g.low && !g.still))
            return rejected(409, "not_stationary");
        if (!g.low && !within_tilt(*reading, .14))
            return rejected(409, "unsafe_posture");
        if (upper_ready && (!arm_hold(*frame_, sent_) || !arm_hold(reading->body, sent_)))
            return rejected(409, "hold_unsettled");
        if (!transfer_ready)
            return rejected(409, "controller_busy");
    } else if (!retake && manual_ && (manual_->client != client || manual_->headset_owner != headset))
        return rejected(409, "manual_owned");
    const Id sample = b["sample"].get<Id>();
    if (a == "manual_vla") {
        if (!manual_ || !manual_->upper_mode())
            return rejected(409, "manual_inactive");
        if (!b.contains("enabled") || !b["enabled"].is_boolean() ||
            b.size() != 5 + b.count("profile") ||
            (b.contains("profile") && b["profile"] != "checkpoint-12000"))
            return rejected(400, "invalid_fields");
        if (b["enabled"] == false) {
            if (sample > sample_)
                return rejected(409, "stale_sample");
            if (manual_->vla) {
                if (sample < manual_->vla_grant_sample)
                    return rejected(409, "replay");
                cancel_upper_plan(true);
            }
            manual_->vla_revision = sample_;
            return ack();
        }
    }
    const bool jog = a == "manual_jog";
    const auto speed_fields = b.count("speed_m_s") + b.count("turn_deg_s");
    const auto speed = [&](const char *key, double fallback) {
        return !b.contains(key) ? fallback : number(b[key]) ? b[key].get<double>() : -1.;
    };
    const double linear = speed("speed_m_s", .15), turn = speed("turn_deg_s", 17.);
    if (jog) {
        auto axis = [&](const char *name) {
            return b.contains(name) && b[name].is_number_integer() && b[name] >= -1 && b[name] <= 1;
        };
        if (b.size() != 8 + speed_fields || !b.contains("jog_id") || !positive_id(b["jog_id"]) ||
            b["jog_id"] > sample || !axis("forward") || !axis("left") || !axis("turn"))
            return rejected(400, "invalid_jog");
        if (!manual_ || !manual_->locomotion() || !manual_->sdk || manual_->head_follow || manual_->ai_busy())
            return rejected(409, "manual_inactive");
        if (b["forward"] == 0 && b["left"] == 0 && b["turn"] == 0) {
            // Release may overtake its own start on the priority connection.
            // Retire its ID even in that case. A delayed release can neither
            // cancel a newer press nor affect a measured-distance move.
            auto &m = *manual_;
            const Id id = b["jog_id"].get<Id>();
            if (sample > sample_)
                return rejected(409, "stale_sample");
            if (id >= m.jog_id) {
                if (g.jogging)
                    gait->stop();
                m.jog_id = id;
                m.jog_sample = std::max(sample, m.jog_sample);
                m.jog_open = false;
            }
            return ack();
        }
    }
    if (!valid || (!g.known && !servicing))
        return rejected(409, "feedback_unavailable");
    if ((jog || a == "manual_move") && !Gait::valid_speed(linear, turn))
        return rejected(400, "invalid_speed");
    if (sample <= manual_stop_sample_ || (transfer && sample <= manual_->transfer_barrier()) ||
        (manual_ && !entering && (retake || a == "manual_mode") && sample <= manual_->aligned_at))
        return rejected(409, "stale_sample");
    if (std::none_of(history_.rbegin(), history_.rend(), [&](const auto &s) {
            return s.id == sample && fresh(t, s.stamp, jog ? .20 : .45);
        }))
        return rejected(409, "stale_sample");
    if (retake) {
        if (b.size() != 5 || !b.contains("mode") || !b["mode"].is_string())
            return rejected(400, "invalid_fields");
        const auto requested = b["mode"].get<std::string>();
        if ((!retake_mode.empty() && requested != retake_mode) ||
            (requested != "upper" && requested != "mobile" && requested != "sport" && !(requested == "full" && manual_ && g.low)))
            return rejected(409, "retake_mode_required");
        Manual next;
        next.client = client;
        next.mode = requested;
        next.sdk = !g.low;
        next.weight = manual_ && manual_->sdk ? manual_->weight : 0;
        if (next.sdk && next.upper_mode())
            next.gait_arms = manual_ && manual_->sdk && manual_->upper_mode()
                                 ? manual_->gait_arms : std::optional<Arm>(reading->body.q);
        next.refreshed = t;
        next.written = next.jog_sample = sample_;
        if (requested == "mobile")
            next.waist = waist_pose(*reading->body.joints);
        std::copy(reading->body.joints->begin(), reading->body.joints->end(), next.goal.begin());
        if (!manual_ && g.low) {
            // Retaking a confirmed low-level hold must not drop its support
            // target to the measured angle, even for a small deviation.
            if (!arm_hold(reading->body, sent_))
                return rejected(409, "hold_unsettled");
            std::copy(sent_.begin(), sent_.end(), next.goal.begin() + 15);
        }
        next.cursor = next.goal;
        if (!prepare_alignment(next, *reading, t))
            return rejected(409, "hold_unsettled");
        // Invalidate old packets under the runtime lock. The new owner
        // inherits no old hand, velocity or pending motion command.
        gait->stop();
        change("manual", "manual_" + requested, t);
        if (fatal_ || mode_ != "manual")
            return rejected(409, "retake_fault");
        manual_ = std::move(next);
        return ack();
    }
    if (a == "manual_mode") {
        if (!b.contains("mode") || !b["mode"].is_string() ||
            b.size() != 5 + b.count("supported") + b.count("direct") + b.count("grounded") +
                        b.count("takeover") + b.count("cancel_pending") ||
            (b.contains("cancel_pending") && (b["mode"] != "off" || b["cancel_pending"] != true)) ||
            (b.contains("takeover") && !b["takeover"].is_boolean()) ||
            (b.contains("supported") && !b["supported"].is_boolean()) ||
            (b.contains("direct") && !b["direct"].is_boolean()) ||
            (b.contains("grounded") && !b["grounded"].is_boolean()))
            return rejected(400, "invalid_fields");
        const auto requested = b["mode"].get<std::string>();
        // A pending handoff completes without changing its epoch. A late
        // cancellation must never start a return in the newly armed mode.
        if (b.contains("cancel_pending") && !entering)
            return rejected(409, "stale_epoch");
        if (manual_ && !fresh(t, manual_->refreshed, lease_seconds))
            return rejected(409, "manual_inactive");
        if (!entering && manual_ && (!manual_motion_idle() || g.moving || g.jogging))
            return rejected(409, "controller_busy");
        if (!entering && manual_ && (!stationary(*reading) || (!g.low && !g.still)))
            return rejected(409, "not_stationary");
        if (requested == "off") {
            if (!manual_ || manual_->releasing)
                return rejected(409, "manual_inactive");
            leave_manual(t, "manual_exit");
            return ack();
        }
        if (manual_ && !armed)
            return rejected(409, "controller_busy");
        if (requested != "upper" && requested != "full" && requested != "mobile" && requested != "sport")
            return rejected(400, "invalid_mode");
        if (following_ || path_ || target_ || playback_ || preset_ || activation_requested_ || g.moving || g.jogging ||
            (!manual_ && left_standby_ && !activated_))
            return rejected(409, "controller_busy");
        const bool regular = requested == "mobile" || requested == "sport";
        const bool from_low_manual = manual_ && !manual_->sdk && g.low && regular && b.value("direct", false);
        const bool from_pause = !manual_ && activated_ && paused_hold_;
        // During a low -> SDK handoff, the 30 Hz writer can run before OR
        // after the first camera packet for the new epoch. Never replace the
        // last published arm target with a sagging measurement on either path.
        if (from_low_manual && !manual_upper_ready(g, t))
            return rejected(409, "controller_busy");
        const bool settle = activated_ && ((!manual_ && !held(t)) ||
            ((!manual_ || from_low_manual) && (!arm_hold(*frame_, sent_) || !arm_hold(reading->body, sent_))));
        const bool paused_target = from_pause && mode_ == "vision" && source_ == "hold" && hold_ &&
                                   distance(sent_, *hold_) <= 1.e-6;
        if (settle && (!b.value("direct", false) || !g.low || (!paused_target && !from_low_manual) ||
                       !runtime_ready_ || !active(t) || !arm_hold(*frame_, sent_, manual_tracking_limit) ||
                       !arm_hold(reading->body, sent_, manual_tracking_limit) || !stationary(*reading)))
            return rejected(409, "hold_unsettled");
        if ((requested == "full" || ((requested == "mobile" || requested == "sport") && g.low)) && !b.value("supported", false))
            return rejected(409, "support_required");
        if (manual_ && manual_->sdk && !g.ready)
            return rejected(409, "gait_not_ready");
        const bool need_low = !g.low && (requested == "full" || (requested == "upper" && g.fsm != 501));
        const bool need_regular = regular && (g.low || g.fsm != 501);
        if (b.value("direct", false) && (need_low || need_regular || settle)) {
            if ((need_low || need_regular) && !b.value("supported", false))
                return rejected(409, "support_required");
            if (need_regular && !b.value("grounded", false))
                return rejected(409, "ground_required");
            if (!g.low && (!g.ai || (g.fsm != 0 && g.fsm != 1 && g.fsm != 4 && g.fsm != 501)))
                return rejected(409, "unsupported_fsm");
            if (need_regular) {
                if (const char *issue = stand_issue(*reading, g))
                    return rejected(409, issue);
            } else {
                if (g.fsm == 501 && !g.odometry)
                    return rejected(409, "odometry_unavailable");
                if (!stationary(*reading) || (g.fsm == 501 && !g.still))
                    return rejected(409, "not_stationary");
            }
            if (requested == "full" && !lower_in_range(*reading->body.joints))
                return rejected(409, "lower_out_of_range");
            Manual next;
            next.client = client;
            next.mode = requested;
            next.entering = true;
            next.headset_owner = headset;
            next.settling_hold = settle;
            next.initial_fsm = g.low ? -1 : g.fsm;
            next.refreshed = t;
            next.deadline = t + 35;
            next.sdk = manual_ && manual_->sdk;
            next.weight = next.sdk ? manual_->weight : 0;
            if (next.sdk)
                next.waist = manual_->waist;
            std::copy(frame_->joints->begin(), frame_->joints->end(), next.goal.begin());
            if (from_low_manual || settle || (activated_ && active(t) && distance(sent_, frame_->q) <= hold_error_limit))
                std::copy(sent_.begin(), sent_.end(), next.goal.begin()+15);
            next.cursor = next.goal;
            if (!prepare_alignment(next, *reading, t))
                return rejected(409, "hold_unsettled");
            change("manual", "manual_handoff", t);
            paused_hold_ = from_pause || from_low_manual;
            manual_ = std::move(next);
            return ack();
        }
        if ((g.low || requested == "full") && !stationary(*reading))
            return rejected(409, "not_stationary");
        if ((requested == "mobile" || requested == "sport") && g.low) {
            // No automatic walk or arm claim after restoring the vendor service.
            // First invalidate all in-flight targets, then disarm under the writer lock.
            change("vision", "manual_restore", t);
            if (activated_ && !device.disarm_low()) {
                fault("low_release_failed", t, true);
                return rejected(409, "low_release_failed");
            }
            activated_ = left_standby_ = ever_ = runtime_ready_ = api_support_ = false;
            published_support_ = 0;
            last_ = -INFINITY;
            if (!gait->restore())
                return rejected(409, "restore_unconfirmed");
            return ack();
        }
        if (requested == "full" && !g.low) {
            if (activated_ || manual_ || g.fsm != 1)
                return rejected(409, "damp_required");
            change("vision", "manual_release", t);
            if (!gait->release())
                return rejected(409, "release_unconfirmed");
            return ack();
        }
        if (!g.low && (!g.ready || activated_))
            return rejected(409, "gait_not_ready");
        if (requested == "full") {
            for (int id = 0; id < 15; ++id) {
                double q = manual_to_deg(id, (*frame_->joints)[id]);
                if (!(q >= manual_joints[id].min_deg && q <= manual_joints[id].max_deg))
                    return {409, {{"error", "lower_out_of_range"}, {"joint", id}}};
            }
        }
        // The manual path may only claim an already released controller. It never
        // calls prepare() or releases an active vendor service.
        if (g.low && !activated_) {
            if (!request_activation(t) || !activate(epoch_, t, [&] { return requested == "upper" ? device.activate_arms_only() : device.activate(); }))
                return rejected(409, "activation_unavailable");
        }
        Manual next;
        next.mode = requested;
        next.client = client;
        next.headset_owner = headset;
        next.refreshed = t;
        next.sdk = !g.low;
        next.weight = manual_ && manual_->sdk ? manual_->weight : 0;
        // Sport returns the arms to the vendor. Reclaiming them starts a
        // new standing reference, even if the owner and FSM did not change.
        if (next.sdk && next.upper_mode())
            next.gait_arms = manual_ && manual_->sdk && manual_->upper_mode()
                                 ? manual_->gait_arms : std::optional<Arm>(reading->body.q);
        if (next.sdk && (!g.still || !stationary(*reading)))
            return rejected(409, "not_stationary");
        if (next.sdk && requested == "sport" && manual_ && next.weight > 0)
            next.waist = manual_->waist;
        if (next.sdk && requested == "mobile") {
            next.waist = waist_pose(*reading->body.joints);
            if (!next.waist)
                return rejected(409, "waist_feedback_invalid");
        }
        std::copy(frame_->joints->begin(), frame_->joints->end(), next.goal.begin());
        if (activated_ && active(t) && distance(sent_, frame_->q) <= hold_error_limit)
            std::copy(sent_.begin(), sent_.end(), next.goal.begin()+15);
        next.cursor = next.goal;
        if (!prepare_alignment(next, *reading, t))
            return rejected(409, "hold_unsettled");
        change("manual", "manual_" + requested, t);
        manual_ = std::move(next);
        return ack();
    }
    if (!manual_ || !fresh(t, manual_->refreshed, lease_seconds))
        return rejected(409, "manual_inactive");
    auto &m = *manual_;
    if (a == "manual_keepalive") {
        if (b.size() != 4)
            return rejected(400, "invalid_fields");
        if (sample <= m.heartbeat)
            return rejected(409, "replay");
        m.heartbeat = sample;
        m.refreshed = t;
        return ack();
    }
    if (a == "manual_hold") {
        // Owner-only cancellation of a preset or measured-distance move.
        // A late request cannot affect the next command or revoke a VLA.
        if (b.size() != 4)
            return rejected(400, "invalid_fields");
        if (m.positioning ? !upper_ready : (!m.locomotion() || !m.sdk || !armed))
            return rejected(409, "not_ready");
        if (sample < m.motion_sample)
            return rejected(409, "replay");
        // Stop may arrive before the motion it cancels. Retire all motion
        // requests issued against a sample that predates this acknowledgement.
        m.base_barrier = m.vision_barrier = sample_;
        if (m.head_follow)
            stop_head();
        if (m.ai_busy())
            m.ai_state = "cancelled";
        if (m.positioning) {
            cancel_upper_plan(true);
            reason_ = "manual_" + m.mode;
        } else if (g.moving && !g.jogging) {
            gait->stop();
        }
        m.written = std::max(m.written, sample_);
        return ack();
    }
    if ((a == "manual_move" || a == "manual_deepseek" || a == "manual_pose" || jog) &&
        sample <= m.base_barrier)
        return rejected(409, "replay");
    if (m.positioning || (m.ai_busy() && (a == "manual_pose" || a == "manual_move" || a == "manual_deepseek")))
        return rejected(409, "controller_busy");
    if (a == "manual_vla" || a == "manual_pose") {
        if (finger_faults_)
            return rejected(409, "finger_fault");
        if (!upper_ready || m.vla || m.vision || m.head_follow)
            return rejected(409, "not_ready");
        if (!hands)
            return rejected(409, "hand_feedback_expired");
        if (!stop_supported)
            return rejected(409, "finger_stop_unavailable");
        if (sample <= m.vla_revision || sample <= m.written)
            return rejected(409, "replay");
        if (a == "manual_pose") {
            if (b.size() != 5 || !b.contains("preset") || b["preset"] != "checkpoint-12000" || !pose_hands)
                return rejected(400, "invalid_preset");
            // A suspended low-level session has no walking odometer.
            if (g.moving || !stationary(*reading) || (m.sdk && (!g.still || !within_tilt(*reading, .14))))
                return rejected(409, "not_stationary");
            for (auto &h : *pose_hands)
                for (double q : h)
                    if (!(q >= 0 && q <= 1))
                        return rejected(409, "invalid_calibration");
            m.positioning = true;
            m.motion_sample = sample_;
            m.holding_fingers = false;
            m.resetting_hands = true;
            m.pose_warning = false;
            m.skipped.fill(false);
            m.arm_finished_at = -INFINITY;
            reason_ = "manual_" + m.mode;
            feedback_issue_ = nullptr;
            feedback_joint_ = -1;
            m.jog_sample = sample_;
            m.jog_open = false;
            m.positioned = false;
            m.fingers = true;
            m.vla_deadline = t + move_ttl;
            m.settled_since = -INFINITY;
            m.goal = m.cursor;
            for (int i = 0; i < 12; ++i) {
                m.cursor[i+29] = (*measured_hands_)[i/6][i%6];
                m.goal[i+29] = (*pose_hands)[i/6][i%6];
                m.hand_error[i] = std::abs(m.goal[i+29] - m.cursor[i+29]);
                m.hand_progress_at[i] = t;
            }
        } else {
            // Discard any earlier manual goal. Only observations collected
            // after this grant may drive the existing upper-body writer.
            m.goal = m.cursor;
            m.vla = true;
            m.vla_grant_sample = sample;
            m.three_views = b.contains("profile");
            m.vla_since = t;
            m.vla_deadline = t + n17_target_ttl;
            seq_ = 0;
            used_sample_ = sample_;
            playback_.reset();
        }
        m.arm_deadline = -INFINITY;
        m.vla_revision = m.written = sample_;
        m.refreshed = t;
        return ack();
    }
    if (jog) {
        const Id id = b["jog_id"].get<Id>();
        const bool start = id == sample;
        if (id < m.jog_id || (!start && (!m.jog_open || id != m.jog_id)))
            return rejected(409, "jog_expired");
        if (sample <= m.jog_sample)
            return rejected(409, "replay");
        m.jog_sample = sample;
        if (!armed || !g.ready)
            return rejected(409, "not_ready");
        if (start && g.moving)
            return rejected(409, "jog_busy");
        if (!gait->jog(b["forward"].get<int>(), b["left"].get<int>(), b["turn"].get<int>(), start,
                       linear, turn)) {
            if (!start)
                m.jog_open = false;
            return rejected(409, start ? "jog_busy" : "jog_expired");
        }
        m.jog_id = id;
        m.jog_open = true;
        m.refreshed = t;
        return ack();
    }
    if (!armed) {
        m.written = std::max(m.written, sample);
        return rejected(409, "not_ready");
    }
    if (sample <= m.written)
        return rejected(409, "replay");
    if (a == "manual_target") {
        if (!upper_ready || m.vla || m.vision || sample <= m.vla_revision)
            return rejected(409, "manual_busy");
        if (b.size() != 6 || !b.contains("seq") || !positive_id(b["seq"]) || !b.contains("q") ||
            !b["q"].is_array() || b["q"].size() != 14 || !std::all_of(b["q"].begin(), b["q"].end(), number))
            return rejected(400, "invalid_target");
        if (b["seq"] <= m.arm_sequence)
            return rejected(409, "replay");
        const auto source = std::find_if(history_.rbegin(), history_.rend(), [&](const Sample &s) {
            return s.id == sample && fresh(t, s.stamp, api_sample_ttl);
        });
        if (source == history_.rend())
            return rejected(409, "stale_sample");
        const auto q = b["q"].get<Arm>();
        if (!valid_arm(q))
            return rejected(400, "invalid_target");
        if (distance(q, source->q) > .12 || distance(q, frame_->q) > .12)
            return rejected(409, "target_too_far");
        m.arm_sequence = b["seq"].get<Id>();
        m.arm_deadline = source->stamp + api_target_ttl;
        std::copy(q.begin(), q.end(), m.goal.begin() + 15);
        m.positioned = false;
    } else if (a == "manual_joint") {
        if (!m.upper_mode() || m.vla || m.vision || m.head_follow || sample <= m.vla_revision)
            return rejected(409, "manual_busy");
        if (b.size() != 6 || !b.contains("joint") || !b["joint"].is_number_integer() ||
            b["joint"] < 0 || b["joint"] >= manual_joints.size() ||
            !b.contains("angle_deg") || !number(b["angle_deg"]))
            return rejected(400, "invalid_joint");
        const int id = b["joint"].get<int>();
        const double angle = b["angle_deg"].get<double>();
        if (id < 15 && m.mode != "full")
            return rejected(409, "joint_not_allowed");
        if (angle < manual_joints[id].min_deg || angle > manual_joints[id].max_deg)
            return rejected(400, "angle_out_of_range");
        if (id >= 29) {
            if (finger_faults_ & (1u << (id-29)))
                return rejected(409, "finger_fault");
            if (!hands)
                return rejected(409, "hand_feedback_expired");
            if (!stop_supported)
                return rejected(409, "finger_stop_unavailable");
            if (m.skipped[id-29]) {
                m.skipped[id-29] = false;
                m.cursor[id] = (*measured_hands_)[(id-29)/6][(id-29)%6];
                m.pose_warning = std::any_of(m.skipped.begin(), m.skipped.end(), [](bool x) { return x; });
            }
            m.holding_fingers = false;
            if (!m.fingers) {
                for (int i = 29; i < 41; ++i)
                    m.cursor[i] = m.goal[i] = (*measured_hands_)[(i-29)/6][(i-29)%6];
                m.fingers = true;
            }
        }
        if (id >= 15 && id < 29 && std::isfinite(m.arm_deadline)) {
            std::copy_n(m.cursor.begin() + 15, 14, m.goal.begin() + 15);
            m.arm_deadline = -INFINITY;
        }
        m.goal[id] = manual_from_deg(id, angle);
        m.positioned = false;
    } else if (a == "manual_deepseek") {
        if (!deepseek_enabled_)
            return rejected(409, "deepseek_unavailable");
        if (!m.locomotion() || !m.sdk || !g.ready || !g.odometry || !g.still || g.moving ||
            m.head_follow || m.jog_open || !within_tilt(*reading, .14))
            return rejected(409, "gait_not_ready");
        if (b.size() != 8 || speed_fields != 2 || !Gait::valid_speed(linear, turn) ||
            !b.contains("instruction") || !b["instruction"].is_string() ||
            !b.contains("max_travel_m") || !number(b["max_travel_m"]))
            return rejected(400, "invalid_fields");
        const auto &text = b["instruction"].get_ref<const std::string &>();
        const auto limit = b["max_travel_m"].get<double>();
        if (text.size() > 512 || text.find_first_not_of(' ') == std::string::npos ||
            std::any_of(text.begin(), text.end(), [](unsigned char ch) { return ch < 32 || ch == 127; }) ||
            limit < .05 || limit > 1.)
            return rejected(400, "invalid_instruction");
        m.ai_state = "pending";
        m.ai_sample = sample;
        m.motion_sample = sample_;
        m.ai_deadline = t + 9;
        m.ai_limit = limit;
        m.ai_speed = linear;
        m.ai_turn = turn;
    } else if (a == "manual_move") {
        if (b.size() != 6 + b.count("lateral_m") + speed_fields || !b.contains("distance_m") || !number(b["distance_m"]) ||
            (b.contains("lateral_m") && !number(b["lateral_m"])) ||
            !b.contains("yaw_deg") || !number(b["yaw_deg"]))
            return rejected(400, "invalid_move");
        const double d = b["distance_m"].get<double>(), yaw = b["yaw_deg"].get<double>();
        const double lateral = b.value("lateral_m", 0.);
        if (std::hypot(d, lateral) > 1 || std::abs(yaw) > 90 || (d == 0 && lateral == 0 && yaw == 0))
            return rejected(400, "invalid_move");
        if (!m.locomotion() || !m.sdk || m.head_follow || !g.ready || g.moving || !gait->move(d, yaw, lateral, linear, turn))
            return rejected(409, "gait_not_ready");
        m.motion_sample = sample_;
    } else
        return rejected(404, "not_found");
    m.refreshed = t;
    m.written = sample;
    return ack();
}
} // namespace g1
