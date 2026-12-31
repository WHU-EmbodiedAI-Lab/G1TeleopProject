#include "g1/deepseek.hpp"
#include "g1/device.hpp"
#include "g1/vision.hpp"

namespace g1 {
namespace {
constexpr double solve_lifetime = 2. / 30.;
constexpr double tracking_timeout = .25;
} // namespace

const char *Control::headset_blocker(double t, const GaitState &g) const {
    if (!gait_ || !manual_upper_ready(g, t))
        return "upper_not_ready";
    const auto &m = *manual_;
    if (m.vla || m.positioning)
        return "controller_busy";
    // Recheck inside the writer lock even if an earlier heartbeat allowed it.
    if (!m.vision) {
        if (!manual_motion_idle())
            return "controller_busy";
        if (g.moving || g.jogging || (!g.low && !g.still))
            return "not_stationary";
    }
    if (!measured_hands_ || !fresh(t, hand_feedback_at_, .15))
        return "hand_feedback_expired";
    if (!fresh(t, bridge_stamp_, .15))
        return "finger_stop_unavailable";
    if (finger_faults_) {
        if (bridge_stopped_ != finger_faults_)
            return "finger_stop_unconfirmed";
        if (!m.headset_owner || (m.mode != "upper" && m.mode != "mobile"))
            return "arms_only_takeover";
        if (m.vision && (m.ai_busy() || m.jog_open || g.moving || g.jogging || (!g.low && !g.still)))
            return "not_stationary";
    }
    // Starting or streaming on a Mac lease would leave following dependent
    // on the other device's keepalive. Require an explicit selection first.
    return m.headset_owner ? nullptr : "takeover_required";
}

bool Control::headset_available(double t) const {
    return gait_ && !headset_blocker(t, gait_->status());
}

void Control::stop_head() {
    if (!manual_)
        return;
    auto &m = *manual_;
    m.vision_barrier = sample_; // A stop can overtake an earlier start on another connection.
    if (m.head_follow) {
        m.base_barrier = m.jog_sample = sample_;
        if (gait_)
            gait_->stop();
    }
    m.head_follow = m.head_jog = false;
    m.head.disarm();
}

void Control::pause_headset() {
    stop_head();
    if (!manual_following())
        return;
    auto &m = *manual_;
    m.vision = false;
    m.written = m.vla_revision = sample_;
    m.goal = m.cursor;
    m.fingers = m.holding_fingers = false;
    if (manual_hold_)
        manual_hold_();
    ++vision_revision_;
}

bool Control::headset_command(const std::string &verb, Id e, Id sample, double t, Device &device,
                              const Reading *reading, std::string *issue) {
    expire(t);
    const auto reject = [&](const std::string &reason) {
        if (issue)
            *issue = reason;
        return false;
    };
    if (verb == "CMD_HEAD_OFF") {
        // The unscoped safety stop remains available. A scoped stop from an
        // older session must not interrupt a subsequent head-follow grant.
        if (e && e != epoch_)
            return reject("stale_epoch");
        stop_head();
        return true;
    }
    const auto selected = headset_mode(verb);
    if (!reading || !fresh(t, reading->body.stamp, .1))
        return reject("feedback_unavailable");
    if (!fresh(t, camera_stamp_, .15))
        return reject("camera_stale");
    if (!e || e != epoch_ || (manual_ && sample <= manual_->vision_barrier))
        return reject("stale_epoch");
    if (selected) {
        if (!independent_)
            return reject("manual_unavailable");
        const bool cancel = verb == "CMD_CANCEL_MODE";
        const bool off = verb == "CMD_OFF" || cancel;
        if (off && (!manual_ || !manual_->headset_owner || manual_->releasing))
            return reject("owner_required");
        if (off && !cancel && manual_->entering)
            return reject("switching");
        if (!manual_ && mode_ != "vision")
            return reject("controller_busy");
        if (manual_ && !manual_->camera_ms)
            return reject("camera_stale");
        // The paired client issues a scoped POST only after the operator
        // confirms support and, for the vendor gait, contact with the floor.
        Json fields{{"client", std::string(32, '0')}, {"runtime_id", runtime_}, {"epoch", e},
                    {"sample", sample}, {"supported", true}, {"direct", true},
                    {"mode", selected}, {"grounded", verb == "CMD_MOBILE" || verb == "CMD_SPORT"}};
        if (manual_ && !manual_->headset_owner)
            fields["takeover"] = true;
        if (cancel)
            fields["cancel_pending"] = true;
        const auto reply = manual("manual_mode", fields, t, device, reading, std::nullopt, true);
        if (reply.first != 200 || (!off && !manual_))
            return reject(reply.second.value("error", "controller_busy"));
        return true;
    }
    if (!manual_ || !manual_->camera_ms)
        return reject("camera_stale");
    if (auto reason = headset_blocker(t, gait_ ? gait_->status() : GaitState{}))
        return reject(reason);
    if (!reading->hands_valid(t) || !reading->finger_stop_supported())
        return reject("finger_stop_unavailable");
    if (!fresh(t, xr_, .15))
        return reject("tracking_stale");
    if (std::none_of(history_.rbegin(), history_.rend(), [&](const Sample &s) {
            return s.id == sample && fresh(t, s.stamp, .45);
        }))
        return reject("stale_sample");
    auto &m = *manual_;
    if (verb == "CMD_START" || verb == "CMD_START_ARMS") {
        // Never turn a normal Start (including an older client's tap) into
        // consent to proceed with a fault, or replay a degraded start as full tracking.
        if ((verb == "CMD_START_ARMS") != (finger_faults_ != 0))
            return reject(finger_faults_ ? "confirm_arms_only" : "stale_sample");
        if (m.vision)
            return reject("controller_busy");
        if (sample <= m.vla_revision || sample <= m.written)
            return reject("stale_sample");
        // Start from the last published cursor, including the lower body in full.
        m.goal = m.cursor;
        m.fingers = m.holding_fingers = m.positioned = false;
        m.arm_deadline = -INFINITY;
        m.vision = true;
        m.vision_since = t;
        m.vision_target = -INFINITY;
        m.vision_barrier = sample_;
        ++vision_revision_;
        if (manual_hold_)
            manual_hold_();
        return true;
    }
    if (finger_faults_)
        return reject("arms_only");
    if (verb != "CMD_HEAD_ON" || !m.vision || m.mode != "mobile" || m.head_follow || m.jog_open ||
        m.ai_busy() || !fresh(t, m.vision_target, .15))
        return false;
    const auto g = gait_->status();
    if (!g.odometry || g.moving || !g.still)
        return false;
    m.head.arm(t);
    m.head_follow = true;
    m.vision_barrier = m.motion_sample = m.jog_sample = m.base_barrier = sample_;
    return true;
}

// The runtime has checked camera geometry before taking its writer lock.
bool Control::headset_frame(const Json &event, double received, double now) {
    const auto invalid = [&] {
        // A stale preview packet cannot invalidate the Mac's latest sample
        // or continuously postpone an explicit idle takeover. If the headset
        // actually owns the lease, preserve the fail-closed movement stop.
        if (manual_ && manual_->headset_owner)
            stop_head();
        return false;
    };
    if (!fresh(now, received, .15) || received <= camera_stamp_) {
        return invalid();
    }
    if (!manual_ || manual_->releasing) {
        if (event.contains("manual_epoch"))
            return false;
        camera_stamp_ = received;
        return true;
    }
    // In-flight packets from the former owner cannot authorize an RPC in
    // the new epoch. Receipt time alone cannot detect buffered tracking.
    auto &m = *manual_;
    if (!event.contains("manual_epoch") || event.at("manual_epoch") != epoch_ ||
        !event.contains("manual_runtime") || event.at("manual_runtime") != runtime_ ||
        !event.contains("ts") || !event.at("ts").is_number_integer() || event.at("ts") <= m.camera_ms ||
        event.at("ts") > max_id) {
        return invalid();
    }
    const auto ms = event.at("ts").get<Id>();
    const double source = ms / 1000.;
    m.camera_offset = std::min(m.camera_offset, received - source);
    const double stamp = std::min(received, source + m.camera_offset);
    if (!fresh(now, stamp, .15)) {
        return invalid();
    }
    m.camera_ms = ms;
    camera_stamp_ = stamp;
    // Headset tracking can never renew a Mac or other API client's session.
    if (m.headset_owner && stamp > since_ && fresh(now, m.refreshed, manual_lease)) {
        m.refreshed = stamp;
        m.heartbeat = sample_;
    }
    if (!m.head_follow)
        return true;
    const auto cmd = m.head.update(event, received, now);
    if (!cmd.valid || !m.vision || !headset_available(now) || !fresh(now, xr_, .15) ||
        !fresh(now, m.vision_target, .15)) {
        stop_head();
        return false;
    }
    if (!cmd.moving()) {
        if (m.head_jog)
            gait_->stop();
        m.head_jog = false;
    } else if (gait_->jog(cmd.forward, cmd.left, cmd.turn, !m.head_jog, cmd.speed_m_s, cmd.turn_deg_s)) {
        m.head_jog = true;
    } else {
        stop_head();
    }
    return true;
}

bool Control::apply_headset(const Output &out, double stamp, double t) {
    auto &m = *manual_;
    if (stamp < m.vision_since || stamp <= m.vision_target || !fresh(t, stamp, solve_lifetime))
        return false;
    if (!headset_available(t) || !valid_arm(out.q) || !out.hands) {
        pause_headset();
        return false;
    }
    for (const auto &hand : *out.hands)
        for (double x : hand)
            if (!(x >= 0 && x <= 1)) {
                pause_headset();
                return false;
            }
    std::copy(out.q.begin(), out.q.end(), m.goal.begin() + 15);
    m.vision_target = stamp;
    if (finger_faults_) {
        // Continue using tracked wrists for IK, but never send any hand packet.
        m.fingers = m.holding_fingers = false;
        return true;
    }
    for (int k = 0; k < 12; ++k) {
        if (!m.fingers)
            m.cursor[29+k] = (*measured_hands_)[k/6][k%6];
        m.goal[29+k] = (*out.hands)[k/6][k%6];
    }
    m.fingers = true;
    return true;
}

void Control::check_tracking(double now, const Reading *reading) {
    auto &m = *manual_;
    if (m.vision) {
        if (!headset_available(now) || !reading || !reading->finger_stop_supported() ||
            !fresh(now, xr_, tracking_timeout) || !fresh(now, camera_stamp_, tracking_timeout) ||
            !fresh(now, std::max(m.vision_since, m.vision_target), tracking_timeout)) {
            pause_headset();
        } else if (m.head_follow && (!m.head.watchdog(now) || !fresh(now, xr_, .15) ||
                                     !fresh(now, m.vision_target, .15))) {
            stop_head();
        }
    }
    if (!m.ai_busy())
        return;
    const auto g = gait_->status();
    if (!g.ready || !g.odometry || g.switching || !reading || !fresh(now, reading->body.stamp, .1) ||
        !fresh(now, m.refreshed, manual_lease) || std::isfinite(m.gait_pause)) {
        gait_->stop();
        m.ai_state = "cancelled";
    } else if (m.ai_state == "pending") {
        if (now >= m.ai_deadline)
            m.ai_state = "expired";
        else if (!g.still || g.moving)
            m.ai_state = "cancelled";
    } else if (!g.moving) {
        m.ai_state = g.reason == "travel_limit" ? "travel_limit" :
                     g.reason == "move_done" ? "completed" : "stopped";
    }
}

// A completion conveys only one relative displacement. The operator's limits,
// current controller state and original request identity are checked again
// after the network wait. No completion ever renews the operator's lease.
void Control::finish_deepseek(Id epoch, Id sample, const DeepSeekAction &action, double now,
                              const Reading *reading) {
    using Kind = DeepSeekAction::Kind;
    expire(now);
    if (epoch != epoch_ || !manual_ || manual_->ai_state != "pending" || sample != manual_->ai_sample)
        return;
    auto &m = *manual_;
    m.ai_state = "cancelled";
    if (!gait_ || !m.locomotion() || !m.sdk || m.entering || m.releasing || m.head_follow || m.positioning ||
        !fresh(now, m.refreshed, manual_lease) || std::isfinite(m.gait_pause) || !ready(now) ||
        !fresh(now, frame_->stamp, .1) || !reading || !fresh(now, reading->body.stamp, .1) ||
        !reading->body.rpy || !(std::abs((*reading->body.rpy)[0]) < .14 && std::abs((*reading->body.rpy)[1]) < .14))
        return;
    const auto g = gait_->status();
    if (!g.ready || !g.sdk_authority || !g.odometry || g.moving || !g.still || g.switching ||
        (m.mode == "mobile" ? !manual_upper_ready(g, now) : m.weight != 0))
        return;
    if (now >= m.ai_deadline)
        m.ai_state = "expired";
    else if (action.kind == Kind::stop) {
        gait_->stop();
        m.ai_state = "stopped";
    } else if (action.kind == Kind::failed)
        m.ai_state = "failed";
    else if (action.kind != Kind::move || !Gait::valid_speed(m.ai_speed, m.ai_turn) ||
             !gait_detail::TravelLimit::accepts(action.distance_m, action.lateral_m, action.yaw_deg, m.ai_limit))
        m.ai_state = "rejected";
    else if (gait_->move(action.distance_m, action.yaw_deg, action.lateral_m, m.ai_speed, m.ai_turn, m.ai_limit))
        m.ai_state = "moving";
    else
        m.ai_state = "failed";
}
} // namespace g1
