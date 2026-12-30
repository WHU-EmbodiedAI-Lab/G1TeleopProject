#include "g1/device.hpp"
#include "g1/manual_joints.hpp"
#include <Eigen/Geometry>

namespace g1 {
namespace {
constexpr double lease_seconds = .85;
// Torso-relative G1 driver order, from coke26d_full's initial state.
constexpr Arm coke_start{.34, .23, .03, -.60, 0, .18, .12,
                         .34, -.23, -.03, -.60, 0, .18, -.12};
constexpr double hand_tolerance = .08;
constexpr double finger_tracking_limit = .22;
constexpr double finger_lead_limit = .25;
constexpr double arm_tracking_limit = .108;
constexpr double arm_lead_limit = .112;
constexpr double waist_warn_limit = .08;
constexpr double enter_blend = 2.0;
constexpr double enter_release_blend = 3.0;
constexpr double release_speed = .18; // gentle return rad/s to avoid abrupt limb motion
constexpr double release_blend = 4.0;
constexpr double estop_release_blend = 2.5;
constexpr double vla_soft_start = .8;
constexpr double pose_soft_start = .6;
constexpr double sample_history_ttl = 1.0;
constexpr double mobile_vla_ttl = 6.0;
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
// The status endpoint and the direct mode request must agree. FSM 4 is the
// first point at which the next command can enable gait balancing.
const char *stand_issue(const Reading &r, const GaitState &g) {
    if (!has_attitude(r))
        return "feedback_unavailable";
    // Already standing in regular gait (FSM 501): do not fail preflight on
    // normal leg balance micro-motion; only reject while actively moving.
    if (g.ai && g.fsm == 501)
        return g.moving ? "not_stationary" : nullptr;
    if (g.ai && g.fsm == 4 && !level_for_balance(r, g.fsm))
        return "stand_not_level";
    if (!g.odometry)
        return "odometry_unavailable";
    if (!g.still || !stationary(r))
        return "not_stationary";
    return nullptr;
}
} // namespace

void Control::record_vla_warning(int joint, const std::string &kind, double value, double limit, double now) {
    vla_step_warning_ = JointWarning{joint, kind, value, limit};
    vla_step_warning_until_ = now + 2.5;
}

Json Control::warnings_json(double now) const {
    Json list = Json::array();
    auto push = [&](const JointWarning &w) {
        list.push_back({{"joint", w.joint >= 0 ? Json(w.joint) : Json(nullptr)},
                        {"kind", w.kind},
                        {"value", w.value},
                        {"limit", w.limit}});
    };
    for (const auto &w : joint_warnings_)
        push(w);
    if (vla_step_warning_ && now < vla_step_warning_until_)
        push(*vla_step_warning_);
    if (arm_speed_warning_ && now < arm_speed_warning_until_)
        push(*arm_speed_warning_);
    if (low_tracking_warning_ && now < low_tracking_warning_until_)
        push(*low_tracking_warning_);
    return list;
}

void Control::isolate_fingers(std::uint16_t, std::optional<double>) {
    // Joint anomalies now report live warnings without isolating motors or
    // interrupting VLA. Keep the helper as a no-op for compatibility.
}

void Control::cancel_mobile_plan(bool hold) {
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

void Control::leave_manual(double now, const char *reason) {
    if (!manual_)
        return;
    if (manual_->entering) {
        change("vision", reason, now);
        api_support_ = activated_;
        return;
    }
    if (manual_->sdk && manual_->weight > 0 && !manual_->releasing) {
        cancel_mobile_plan();
        // Smoothly release SDK authority whenever regular gait is still active
        // so arms never snap back violently to the factory stance. Only an
        // explicit manual_exit runs the slow return trajectory first; all other
        // exits immediately start the gentle 4 s S-curve weight blend.
        const std::string why(reason);
        if (frame_ && fresh(now, frame_->stamp, .10) && gait_ && gait_->status().sdk_authority) {
            auto &m = *manual_;
            // GCC 9's libstdc++ rejects the empty-argument form here for
            // this nested aggregate; constructing the value explicitly is
            // equivalent and keeps the native robot build portable.
            auto &h = m.handover.emplace(Manual::Handover{});
            h.weight = m.weight;
            h.origin = m.weight >= .99 && active(now) && valid_arm(sent_) &&
                       distance(sent_, frame_->q) <= .108 ? sent_ : frame_->q;
            const bool align_return = why == "manual_exit" && m.weight >= .99 &&
                                      m.gait_arms && valid_arm(*m.gait_arms);
            h.target = align_return ? *m.gait_arms : h.origin;
            h.duration = align_return ? 1.5 * distance(h.origin, h.target) / release_speed : 0.;
            if (h.duration > 0)
                h.duration = std::max(h.duration, 1.0);
            h.blending = !align_return;
            std::copy(h.origin.begin(), h.origin.end(), m.cursor.begin()+15);
            m.goal = m.cursor;
        }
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
    api_support_ = low;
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
    if (manual_ || vision_sdk_)
        change("stopped", "shutdown", now);
    release_sdk_weight_ = 0;
    if (release_sdk_ && ready(now))
        manual_step(now, emit);
}

void Control::manual_watchdog(double now, Device &device, const Reading *reading) {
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
    if (vision_sdk_ && (!state.sdk_authority || state.switching)) {
        gait_issue_ = gait_issue(state);
        release_vision_sdk(now);
        change("vision", "gait_lost", now);
        return;
    }
    if (!manual_)
        return;
    if (manual_->entering) {
        advance_handoff(now, device, reading);
        return;
    }
    if (manual_->sdk && !state.sdk_authority) {
        gait_issue_ = gait_issue(state);
        change("vision", "gait_lost", now);
        return;
    }
    if (!manual_->sdk && (!state.known || !state.low)) {
        leave_manual(now, "low_authority_lost");
        return;
    }
    if (manual_->releasing)
        return;
    if (manual_->vla && (now >= manual_->vla_deadline || !measured_hands_))
        cancel_mobile_plan(true);
    if (manual_->positioning && (!measured_hands_ ||
        !state.still || state.moving || !reading || !within_tilt(*reading, .14))) {
        cancel_mobile_plan();
        reason_ = "pose_interrupted";
    } else if (manual_->positioning && now >= manual_->vla_deadline) {
        // The position deadline bounds the reset, not the operator's lease.
        manual_->pose_warning = true;
        cancel_mobile_plan(true);
        reason_ = "manual_mobile";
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
    if (manual_->waist) {
        if (!reading || !reading->body.joints || !fresh(now, reading->body.stamp, .1) ||
            !waist_pose(*reading->body.joints))
            return fault("waist_feedback_invalid", now);
        // Track measured waist smoothly during SDK fade-in so waist stiffness
        // engages gently without triggering a premature deviation pause.
        if (manual_->sdk && manual_->weight < 1.)
            manual_->waist = waist_pose(*reading->body.joints);
    }
    if (manual_->sdk && !state.ready) {
        // Odometry hiccup while regular gait (FSM 501) is still active: stop
        // locomotion only, without cancelling VLA or dropping upper-body hold.
        auto &m = *manual_;
        if (!std::isfinite(m.gait_pause)) {
            gait_issue_ = gait_issue(state);
            m.gait_pause = now;
            gait_->stop();
            m.jog_open = false;
        }
        m.jog_sample = sample_;
        return;
    }
    if (std::isfinite(manual_->gait_pause)) {
        manual_->gait_pause = -INFINITY;
        manual_->jog_sample = sample_;
        gait_issue_ = nullptr;
    }
    if (manual_->mode == "mobile" && active(now) && fresh(now, frame_->stamp, .1))
        gait_->renew();
}

void Control::advance_handoff(double t, Device &device, const Reading *reading) {
    auto &m = *manual_;
    const auto state = gait_->status();
    const bool regular = m.mode == "mobile";
    const auto abort = [&](const std::string &why) {
        change("vision", why, t);
        api_support_ = activated_;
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
        if (activated_ && !device.disarm_low()) {
            fault("low_release_failed", t, true);
            return;
        }
        if (revoke_)
            revoke_();
        activated_ = left_standby_ = ever_ = runtime_ready_ = api_support_ = false;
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
    m.weight = m.weight_progress = 0;
    if (regular) {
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
        // Smoothly fade arm_weight down instead of snapping to zero in one tick
        // whenever regular gait is still active (e.g. e-stop or unexpected release).
        if (release_sdk_weight_ > 0 && emit && frame_ && fresh(t, frame_->stamp, .10) &&
            gait_ && gait_->status().sdk_authority) {
            const double dt = std::isfinite(release_sdk_last_)
                                  ? std::clamp(t - release_sdk_last_, 0., .04)
                                  : (1. / 30.);
            release_sdk_last_ = t;
            release_sdk_fade_ = std::min(estop_release_blend, release_sdk_fade_ + dt);
            const double w = release_sdk_weight_ * (1. - ease(release_sdk_fade_ / estop_release_blend));
            if (release_sdk_has_q_) {
                for (int i = 0; i < 14; ++i)
                    release_sdk_q_[i] = std::clamp(release_sdk_q_[i], frame_->q[i] - .06, frame_->q[i] + .06);
                out.q = release_sdk_q_;
            }
            if (w > 1.e-4 && release_sdk_waist_ && frame_->joints) {
                if (const auto measured = waist_pose(*frame_->joints)) {
                    const double u = ease(release_sdk_fade_ / estop_release_blend);
                    Waist wq{};
                    for (int k = 0; k < 3; ++k) {
                        const double target = (*release_sdk_waist_)[k] + u * ((*measured)[k] - (*release_sdk_waist_)[k]);
                        wq[k] = std::clamp(target, (*measured)[k] - .11, (*measured)[k] + .11);
                    }
                    out.waist = wq;
                }
            }
            out.arm_weight = w <= 1.e-4 ? 0. : w;
            out.source = "hold";
            if (emit(out).result == Publication::sent) {
                if (out.arm_weight == 0.) {
                    release_sdk_ = false;
                    release_sdk_weight_ = 0;
                    release_sdk_last_ = -INFINITY;
                }
            } else {
                release_sdk_weight_ = 0;
                release_sdk_last_ = -INFINITY;
                fault("arm_sdk_release_failed", t);
            }
            return false;
        }
        // Weight zero also revokes SDK ownership when gait is gone or shutting down.
        out.arm_weight = 0;
        out.source = "hold";
        release_sdk_weight_ = 0;
        release_sdk_last_ = -INFINITY;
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
    joint_warnings_.clear();
    const double dt = std::isfinite(last_) ? std::clamp(t - last_, 0., .04) : 0.;
    out.arm_sdk = m.sdk;
    if (m.sdk) {
        if (m.handover) {
            advance_release(m, dt);
        } else if (m.entering) {
            if (m.heartbeat) {
                m.weight_progress = std::max(0., m.weight_progress - dt * (enter_blend / enter_release_blend));
                m.weight = ease(m.weight_progress / enter_blend);
            }
        } else if (m.releasing) {
            m.weight_progress = std::max(0., m.weight_progress - dt * (enter_blend / release_blend));
            m.weight = ease(m.weight_progress / enter_blend);
        } else {
            m.weight_progress = std::min(enter_blend, m.weight_progress + dt);
            m.weight = ease(m.weight_progress / enter_blend);
        }
        out.arm_weight = m.weight;
        if (m.waist && m.weight > 0) {
            const auto measured = waist_pose(*frame_->joints);
            if (!measured) {
                fault("waist_feedback_invalid", t);
                return false;
            }
            // Follow measured waist while fading in or releasing without handover.
            const bool follow = m.entering || m.weight < 1. || (m.releasing && !m.handover);
            if (follow) {
                out.waist = measured;
            } else if (m.handover) {
                const double u = ease(m.handover->fade / release_blend);
                Waist wq{};
                for (int k = 0; k < 3; ++k) {
                    const double target = (*m.waist)[k] + u * ((*measured)[k] - (*m.waist)[k]);
                    wq[k] = std::clamp(target, (*measured)[k] - .11, (*measured)[k] + .11);
                }
                out.waist = wq;
            } else {
                // Report waist tracking deviation as a warning and soft-clamp
                // output within 0.11 rad of measured so VLA never stops.
                Waist wq{};
                double worst_err = 0;
                int worst_joint = -1;
                for (int k = 0; k < 3; ++k) {
                    const double diff = std::abs((*m.waist)[k] - (*measured)[k]);
                    if (diff > worst_err) {
                        worst_err = diff;
                        worst_joint = 12 + k;
                    }
                    const int id = 12 + k;
                    const double lo = manual_from_deg(id, manual_joints[id].min_deg);
                    const double hi = manual_from_deg(id, manual_joints[id].max_deg);
                    wq[k] = std::clamp(std::clamp((*m.waist)[k], (*measured)[k] - .11, (*measured)[k] + .11), lo, hi);
                }
                if (worst_err > waist_warn_limit)
                    joint_warnings_.push_back({worst_joint, "waist_tracking", worst_err, waist_warn_limit});
                out.waist = wq;
            }
        }
    } else {
        ever_ = true;
        out.gravity_scale = std::min(1., published_support_ + dt / 2.);
    }
    if (!m.entering && m.mode == "full")
        out.lower.emplace();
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
    out.finger_stops = 0;
    if (m.fingers && measured_hands_)
        out.hands = *measured_hands_;
    bool hands_settled = true;
    for (int id = out.lower ? 0 : 15; id < (out.hands ? 41 : 29); ++id) {
        auto &cursor = m.cursor[id];
        const double measured = id < 29 ? frame_->joints->at(id)
                                        : measured_hands_->at((id-29)/6)[(id-29)%6];
        if (m.handover) {
            // advance_release has already produced all 14 arm setpoints. Warn
            // and clamp instead of faulting so smooth release always finishes.
            const double gap = std::abs(cursor - measured);
            if (gap > arm_tracking_limit) {
                joint_warnings_.push_back({id, "arm_tracking", gap, arm_tracking_limit});
                cursor = std::clamp(cursor, measured - arm_lead_limit, measured + arm_lead_limit);
            }
        } else if (m.releasing || (m.entering && m.sdk) || (m.sdk && m.weight < 1) ||
                   (id >= 29 && m.positioning && m.skipped[id-29])) {
            cursor = m.goal[id] = measured;
        } else {
            double speed_scale = 1.;
            if (id < 29) {
                if (m.vla && std::isfinite(m.vla_ramp_since))
                    speed_scale = std::max(.15, ease((t - m.vla_ramp_since) / vla_soft_start));
                else if (m.positioning && !m.resetting_hands && std::isfinite(m.pose_arm_since))
                    speed_scale = std::max(.15, ease((t - m.pose_arm_since) / pose_soft_start));
            }
            const double step = manual_from_deg(id, manual_joints[id].speed_deg_s * speed_scale * dt);
            const double gap = std::abs(cursor - measured);
            if (id < 29 && gap > arm_tracking_limit)
                joint_warnings_.push_back({id, "arm_tracking", gap, arm_tracking_limit});
            if (id >= 29 && !m.positioning && gap > finger_tracking_limit)
                joint_warnings_.push_back({id, "finger_tracking", gap, finger_tracking_limit});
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
                    // No progress despite fresh packets. Skip during reset only.
                    m.pose_warning = m.skipped[k] = true;
                    m.goal[id] = cursor = measured;
                    increment = 0.;
                }
                increment = std::clamp(increment, std::min(0., measured - reset_lead - cursor),
                                                  std::max(0., measured + reset_lead - cursor));
                hands_settled &= close && std::abs(m.goal[id] - cursor - increment) < 1.e-5;
            } else if (id >= 29) {
                // Bound cursor lead around measured so a lagging finger warns
                // (> 0.22) without winding up to the end stop, while VLA keeps running.
                increment = std::clamp(increment, std::min(0., measured - finger_lead_limit - cursor),
                                                  std::max(0., measured + finger_lead_limit - cursor));
            } else if (m.positioning && !m.resetting_hands) {
                increment = std::clamp(increment, std::min(0., measured - .08 - cursor),
                                                  std::max(0., measured + .08 - cursor));
            } else {
                // Keep commanded body/arm cursor smoothly within the 0.12 rad
                // driver envelope so lagging joints warn instead of stopping.
                increment = std::clamp(increment, std::min(0., measured - arm_lead_limit - cursor),
                                                  std::max(0., measured + arm_lead_limit - cursor));
            }
            cursor += increment;
            if (id < 29) {
                const double lo = manual_from_deg(id, manual_joints[id].min_deg);
                const double hi = manual_from_deg(id, manual_joints[id].max_deg);
                cursor = std::clamp(std::clamp(cursor, measured - .114, measured + .114), lo, hi);
            } else {
                cursor = std::clamp(cursor, 0., 1.);
            }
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
            m.pose_arm_since = t;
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
            reason_ = "manual_mobile";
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
    if (m.sdk && !m.entering && m.weight < 1)
        m.written = sample_;
    if (m.entering && m.sdk && m.weight == 0) {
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
                      const std::optional<Hands> &pose_hands) {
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
    const bool switching = entering || g.switching || release_sdk_ || (manual_ && manual_->releasing);
    const bool valid = ready(t) && fresh(t, frame_->stamp, .10) && frame_->joints && reading &&
                       fresh(t, reading->body.stamp, .10) && reading->body.joints;
    const bool hands = valid && measured_hands_ && reading->hands_valid(t);
    const bool stop_supported = hands && reading->finger_stop_supported();
    const bool waist_active = manual_ && manual_->sdk && manual_->waist && !switching &&
                               manual_->weight >= 1 && valid && active(t) && source_ == "manual" && g.sdk_authority;
    const bool armed = manual_ && !switching && valid && active(t) && source_ == "manual" &&
                       (manual_->mode != "mobile" || waist_active) &&
                       (manual_->sdk ? g.sdk_authority && manual_->weight >= 1 : g.known && g.low);
    // Live alignment is informational only. It never gates a VLA grant.
    int pose_joint = -1;
    double worst = 0;
    bool pose_ready = !finger_faults_ && armed && manual_->mode == "mobile" && hands && pose_hands &&
                      !manual_->positioning && !manual_->pose_warning;
    if (armed && manual_->mode == "mobile" && hands && pose_hands &&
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
        g.low ? "upper" : (last_manual_mode_ == "mobile" || last_manual_mode_ == "upper")
            ? last_manual_mode_ : "";
    const auto retake_issue = [&]() -> const char * {
        if (!gait || simulation_ || !stop_only_)
            return "retake_unsupported";
        if (emergency_latched_ || emergency())
            return "retake_emergency";
        if (fatal_ || restart_ || (mode_ == "stopped" &&
            (last_manual_mode_.empty() || activated_ || ever_ ||
             (reason_ != "invalid_feedback" && reason_ != "waist_tracking_error" &&
              reason_ != "waist_feedback_invalid" && reason_ != "manual_feedback_expired" &&
              reason_ != "feedback_timeout"))))
            return "retake_fault";
        if (switching || g.moving || activation_requested_ || following_ || target_ || vision_sdk_ ||
            (manual_ && manual_->positioning) ||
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
            const bool controlled = manual_ && !entering && !isolated && (id < 29 || stop_supported) &&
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
                              {"writable", available && armed && controlled && !manual_->vla && !manual_->positioning}});
        }
        const char *issue = valid && g.known ? stand_issue(*reading, g) : "feedback_unavailable";
        const char *blocked = retake_issue();
        const auto progress = entering && !manual_->submitted
                                ? (manual_->sdk && manual_->heartbeat ? "arm_release" : "handoff_wait_lease")
                                : g.reason;
        return {200, {{"runtime_id", runtime_}, {"epoch", epoch_}, {"sample", sample_},
                      {"direct_modes", true}, {"standby_ready", !issue}, {"preflight", issue ? issue : "ready"},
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
                      {"joint_warnings", warnings_json(t)},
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
    const bool servicing = (entering || (manual_ && manual_->sdk && g.sdk_authority)) &&
                           (a == "manual_keepalive" ||
                           (a == "manual_mode" && b.contains("mode") && b["mode"] == "off"));
    if (switching && !servicing)
        return rejected(409, "switching");
    if (!retake && manual_ && manual_->client != client)
        return rejected(409, "manual_owned");
    const Id sample = b["sample"].get<Id>();
    if (a == "manual_vla") {
        if (!manual_ || manual_->mode != "mobile" || !manual_->sdk)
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
                cancel_mobile_plan(true);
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
        if (!manual_ || manual_->mode != "mobile" || !manual_->sdk)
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
    if (sample <= manual_stop_sample_)
        return rejected(409, "stale_sample");
    if (std::none_of(history_.rbegin(), history_.rend(), [&](const auto &s) {
            return s.id == sample && fresh(t, s.stamp, jog ? .20 : sample_history_ttl);
        }))
        return rejected(409, "stale_sample");
    if (retake) {
        if (b.size() != 5 || !b.contains("mode") || !b["mode"].is_string())
            return rejected(400, "invalid_fields");
        const auto requested = b["mode"].get<std::string>();
        if ((!retake_mode.empty() && requested != retake_mode) ||
            (requested != "upper" && requested != "mobile" && !(requested == "full" && manual_ && g.low)))
            return rejected(409, "retake_mode_required");
        Manual next;
        next.client = client;
        next.mode = requested;
        next.sdk = !g.low;
        next.weight = manual_ && manual_->sdk ? manual_->weight : 0;
        next.weight_progress = manual_ && manual_->sdk ? manual_->weight_progress : 0;
        if (next.sdk)
            next.gait_arms = manual_ && manual_->sdk ? manual_->gait_arms :
                             std::optional<Arm>(reading->body.q);
        next.refreshed = t;
        next.written = next.jog_sample = sample_;
        if (requested == "mobile")
            next.waist = waist_pose(*reading->body.joints);
        std::copy(reading->body.joints->begin(), reading->body.joints->end(), next.goal.begin());
        next.cursor = next.goal;
        // Invalidate old packets under the runtime lock. A fresh lease
        // starts from the measured posture with no hand or velocity command.
        gait->stop();
        change("manual", "manual_" + requested, t);
        if (fatal_ || mode_ != "manual")
            return rejected(409, "retake_fault");
        manual_ = std::move(next);
        return ack();
    }
    if (a == "manual_mode") {
        if (!b.contains("mode") || !b["mode"].is_string() ||
            b.size() != 5 + b.count("supported") + b.count("direct") + b.count("grounded") ||
            (b.contains("supported") && !b["supported"].is_boolean()) ||
            (b.contains("direct") && !b["direct"].is_boolean()) ||
            (b.contains("grounded") && !b["grounded"].is_boolean()))
            return rejected(400, "invalid_fields");
        const auto requested = b["mode"].get<std::string>();
        if (requested == "off") {
            if (!manual_ || !manual_->releasing)
                leave_manual(t, "manual_exit");
            return ack();
        }
        if (manual_ && (manual_->vla || manual_->positioning))
            return rejected(409, "controller_busy");
        if (requested != "upper" && requested != "full" && requested != "mobile")
            return rejected(400, "invalid_mode");
        if (following_ || path_ || target_ || activation_requested_ || g.moving ||
            (!manual_ && activated_ && !held(t)) || (!manual_ && left_standby_ && !activated_) ||
            (!manual_ && vision_sdk_ && (requested == "full" || g.low || !g.sdk_authority)))
            return rejected(409, "controller_busy");
        if ((requested == "full" || (requested == "mobile" && g.low)) && !b.value("supported", false))
            return rejected(409, "support_required");
        const bool regular = requested == "mobile";
        if (manual_ && manual_->sdk && !g.sdk_authority)
            return rejected(409, "gait_not_ready");
        const bool need_low = !g.low && (requested == "full" || (requested == "upper" && g.fsm != 501));
        const bool need_regular = regular && (g.low || g.fsm != 501);
        if (b.value("direct", false) && (need_low || need_regular)) {
            if (!b.value("supported", false))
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
            next.initial_fsm = g.low ? -1 : g.fsm;
            next.refreshed = t;
            next.deadline = t + 35;
            next.sdk = manual_ && manual_->sdk;
            next.weight = next.sdk ? manual_->weight : 0;
            next.weight_progress = next.sdk ? manual_->weight_progress : 0;
            if (next.sdk)
                next.waist = manual_->waist;
            std::copy(frame_->joints->begin(), frame_->joints->end(), next.goal.begin());
            if (activated_ && active(t) && distance(sent_, frame_->q) <= hold_error_limit)
                std::copy(sent_.begin(), sent_.end(), next.goal.begin()+15);
            next.cursor = next.goal;
            change("manual", "manual_handoff", t);
            manual_ = std::move(next);
            return ack();
        }
        if ((g.low || requested == "full") && !stationary(*reading))
            return rejected(409, "not_stationary");
        if (requested == "mobile" && g.low) {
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
        if (!g.low && (!g.sdk_authority || activated_))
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
        const bool keep_sdk = manual_ && manual_->sdk && !manual_->entering && !manual_->releasing;
        const bool adopt_vision_sdk = !manual_ && vision_sdk_ && !g.low && g.sdk_authority;
        Manual next;
        next.mode = requested;
        next.client = client;
        next.refreshed = t;
        next.sdk = !g.low;
        next.weight = keep_sdk ? manual_->weight : adopt_vision_sdk ? vision_sdk_weight_ : 0;
        next.weight_progress = keep_sdk ? manual_->weight_progress : adopt_vision_sdk ? vision_sdk_progress_ : 0;
        if (next.sdk)
            next.gait_arms = keep_sdk ? manual_->gait_arms : std::optional<Arm>(reading->body.q);
        if (next.sdk && regular) {
            if (g.moving)
                return rejected(409, "not_stationary");
            next.waist = (keep_sdk && manual_->waist) ? manual_->waist :
                         (adopt_vision_sdk && vision_sdk_waist_) ? vision_sdk_waist_ :
                         waist_pose(*reading->body.joints);
            if (!next.waist)
                return rejected(409, "waist_feedback_invalid");
        }
        std::copy(frame_->joints->begin(), frame_->joints->end(), next.goal.begin());
        if (keep_sdk && next.weight > 0) {
            // Preserve the exact active arm/hand setpoints across upper <-> mobile
            // so switching modes causes zero limb twitch.
            for (int id = 15; id < 29; ++id)
                next.goal[id] = std::clamp(manual_->cursor[id], (*frame_->joints)[id] - .08, (*frame_->joints)[id] + .08);
            if (manual_->fingers && measured_hands_) {
                next.fingers = true;
                for (int id = 29; id < 41; ++id)
                    next.goal[id] = manual_->cursor[id];
            }
        } else if ((activated_ || adopt_vision_sdk) && active(t) && distance(sent_, frame_->q) <= hold_error_limit) {
            std::copy(sent_.begin(), sent_.end(), next.goal.begin()+15);
        }
        next.cursor = next.goal;
        if (adopt_vision_sdk) {
            vision_sdk_ = false;
            vision_sdk_weight_ = 0;
            vision_sdk_progress_ = 0;
            vision_sdk_waist_.reset();
            runtime_ready_ = false;
        }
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
        if (m.mode != "mobile" || !m.sdk || !armed)
            return rejected(409, "not_ready");
        if (!m.motion_sample || sample < m.motion_sample)
            return rejected(409, "replay");
        if (m.positioning) {
            cancel_mobile_plan(true);
            reason_ = "manual_mobile";
        } else if (g.moving && !g.jogging) {
            gait->stop();
        }
        m.written = std::max(m.written, sample_);
        return ack();
    }
    if (m.positioning)
        return rejected(409, "controller_busy");
    if (a == "manual_vla" || a == "manual_pose") {
        if (!armed || m.mode != "mobile" || !waist_active || !g.sdk_authority || m.vla)
            return rejected(409, "not_ready");
        if (!hands)
            return rejected(409, "hand_feedback_expired");
        if (sample <= m.vla_revision || sample <= m.written)
            return rejected(409, "replay");
        if (a == "manual_pose") {
            if (b.size() != 5 || !b.contains("preset") || b["preset"] != "checkpoint-12000" || !pose_hands)
                return rejected(400, "invalid_preset");
            if (g.moving || !within_tilt(*reading, .14))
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
            m.pose_arm_since = -INFINITY;
            reason_ = "manual_mobile";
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
            // after this grant may drive the arm SDK channel.
            m.goal = m.cursor;
            m.skipped.fill(false);
            m.vla = true;
            m.vla_grant_sample = sample;
            m.three_views = b.contains("profile");
            m.vla_since = t;
            m.vla_ramp_since = t;
            m.vla_deadline = t + mobile_vla_ttl;
            seq_ = 0;
            used_sample_ = sample_;
            playback_.reset();
        }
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
    if (a == "manual_joint") {
        if (m.vla || sample <= m.vla_revision)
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
            if (!hands)
                return rejected(409, "hand_feedback_expired");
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
        m.goal[id] = manual_from_deg(id, angle);
        m.positioned = false;
    } else if (a == "manual_move") {
        if (b.size() != 6 + b.count("lateral_m") + speed_fields || !b.contains("distance_m") || !number(b["distance_m"]) ||
            (b.contains("lateral_m") && !number(b["lateral_m"])) ||
            !b.contains("yaw_deg") || !number(b["yaw_deg"]))
            return rejected(400, "invalid_move");
        const double d = b["distance_m"].get<double>(), yaw = b["yaw_deg"].get<double>();
        const double lateral = b.value("lateral_m", 0.);
        if (std::hypot(d, lateral) > 1 || std::abs(yaw) > 90 || (d == 0 && lateral == 0 && yaw == 0))
            return rejected(400, "invalid_move");
        if (m.mode != "mobile" || !m.sdk || !g.ready || g.moving || !gait->move(d, yaw, lateral, linear, turn))
            return rejected(409, "gait_not_ready");
        m.motion_sample = sample_;
    } else
        return rejected(404, "not_found");
    m.refreshed = t;
    m.written = sample;
    return ack();
}
} // namespace g1
