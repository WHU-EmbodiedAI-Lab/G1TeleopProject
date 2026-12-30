#include "g1/gait.hpp"
#include "g1/control.hpp"
#include <dds/dds.hpp>
#include <linux/sched.h>
#include <unitree/idl/go2/SportModeState_.hpp>
#include <unitree/idl/hg/SportModeState_.hpp>
#include <unitree/robot/b2/motion_switcher/motion_switcher_client.hpp>
#include <unitree/robot/g1/loco/g1_loco_client.hpp>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
namespace g1 {
namespace {
using Loco = unitree::robot::g1::LocoClient;
using Switcher = unitree::robot::b2::MotionSwitcherClient;
using Odom = unitree_go::msg::dds_::SportModeState_;
using Sport = unitree_hg::msg::dds_::SportModeState_;
using namespace std::chrono_literals;
constexpr double rad = 3.141592653589793 / 180;
constexpr double lease = .150, max_age = .300;
constexpr double jog_lease = .250;
constexpr float command_duration = .12f, rpc_timeout = .08f;
// G1-29, three waist joints, ai_sport 8.7: Regular (R1+X) only.
// Running mode and newer firmware-specific controllers are not interchangeable.
constexpr int regular_fsm = 501;
double wrap(double a) { return std::remainder(a, 360 * rad); }
struct Mode {
    int fsm = -1;
    bool known = false, low = false, ai = false, ready = false;
};
static_assert(std::atomic<Mode>::is_always_lock_free);
Mode observe(Switcher &service, Loco &loco, bool *unanswered = nullptr) {
    if (unanswered)
        *unanswered = false;
    std::string form, name;
    Mode m;
    // One bounded attempt per poll. A missed read is reported through
    // *unanswered so the caller can back off instead of flooding the
    // vendor RPC endpoints (shared with motion_switcher).
    if (service.CheckMode(form, name) != 0) {
        if (unanswered)
            *unanswered = true;
        return m;
    }
    if (form != "0")
        return m;
    m.known = true;
    m.low = name.empty();
    m.ai = name == "ai";
    if (m.ai && loco.GetFsmId(m.fsm) != 0) {
        if (unanswered)
            *unanswered = true;
        m.fsm = -1;
    }
    return m;
}
struct Pose {
    double x = 0, y = 0, yaw = 0, stamp = -INFINITY;
    bool still = false;
};
// On PC2 rt/odommodestate is the GO2 schema. The HG rt/sportmodestate
// carries FSM information, not an odometry measurement.
struct Odometry {
    dds::domain::DomainParticipant domain{0};
    dds::sub::Subscriber sub{domain};
    dds::topic::Topic<Odom> topic{domain, "rt/odommodestate"};
    dds::sub::DataReader<Odom> reader{sub, topic,
        sub.default_datareader_qos() << dds::core::policy::History::KeepLast(1)};
    Pose pose;
    double last_source = -INFINITY;
    unsigned consecutive = 0;
    bool update() {
        for (const auto &sample : reader.take()) {
            if (!sample.info().valid()) {
                consecutive = 0;
                continue;
            }
            const auto &s = sample.data();
            const auto sent = sample.info().timestamp();
            const double now = monotonic();
            const double wall = std::chrono::duration<double>(
                std::chrono::system_clock::now().time_since_epoch()).count();
            const double source = s.stamp().sec() + s.stamp().nanosec() * 1.e-9;
            const double message = sent.sec() + sent.nanosec() * 1.e-9;
            const double age = wall - std::min(source, message);
            const auto &rpy = s.imu_state().rpy();
            const double speed = std::hypot(s.velocity()[0], s.velocity()[1]);
            const double turn = std::abs(s.yaw_speed());
            const Pose p{s.position()[0], s.position()[1], rpy[2], now - std::max(0., age),
                         speed < .15 && turn < .25};
            if (s.error_code() || s.stamp().nanosec() >= 1000000000 || source <= last_source ||
                std::max(source, message) > wall + .005 || age >= max_age ||
                !std::isfinite(p.x) || !std::isfinite(p.y) || !std::isfinite(p.yaw) ||
                !(std::abs(rpy[0]) < .40 && std::abs(rpy[1]) < .40 && speed < .9 && turn < 1.8)) {
                consecutive = 0;
                continue;
            }
            const double dt = source - last_source;
            if (dt > max_age || std::hypot(p.x - pose.x, p.y - pose.y) > .04 + .9 * dt ||
                std::abs(wrap(p.yaw - pose.yaw)) > .06 + 1.8 * dt)
                consecutive = 0;
            pose = p;
            last_source = source;
            consecutive = std::min(3u, consecutive + 1);
        }
        return consecutive >= 3 && fresh(monotonic(), pose.stamp, max_age);
    }
};
struct SpeedLimits {
    double linear = .15;        // m/s
    double angular = 17 * rad;  // rad/s, converted once at the API boundary
    double lateral() const { return linear * (2. / 3.); }
};
struct Velocity {
    double vx = 0, vy = 0, omega = 0;
    // Scale both components together to preserve the requested direction.
    void limit(const SpeedLimits &limits) {
        const double scale = std::max({1., std::hypot(vx, vy) / limits.linear, std::abs(vy) / limits.lateral()});
        vx /= scale;
        vy /= scale;
        omega = std::clamp(omega, -limits.angular, limits.angular);
    }
};
struct Walk {
    Pose origin;
    double target_x, target_y, yaw;
    double started, progress;
    SpeedLimits limits;
    double best = 0, next_write = 0, settle = 0;
    bool turning = false;
    Velocity velocity{};
    // Each leg is one-way. Stop at or just before the goal, never hunt
    // backwards for an exact coordinate after crossing it.
    const char *step(const Pose &p, double now, double &left_x, double &left_y, double &degrees) {
        const double dx = p.x - origin.x, dy = p.y - origin.y;
        const double forward = dx * std::cos(origin.yaw) + dy * std::sin(origin.yaw);
        const double lateral = dy * std::cos(origin.yaw) - dx * std::sin(origin.yaw);
        const double heading = wrap(p.yaw - origin.yaw);
        left_x = target_x - forward;
        left_y = target_y - lateral;
        degrees = wrap(yaw - heading) / rad;
        velocity = {};
        const double distance = std::hypot(target_x, target_y);
        // Preserve the original timeout margin at the default speed, even
        // for sideways travel. The independent no-progress timer stays fixed.
        if (now - started > 4 + 1.8 * (distance / limits.linear + std::abs(yaw) / limits.angular))
            return "move_timeout";
        if (distance == 0)
            turning = true;
        const double ux = distance ? target_x / distance : 0;
        const double uy = distance ? target_y / distance : 0;
        const double cross_track = ux * lateral - uy * forward;
        const double remaining = std::hypot(left_x, left_y);
        if (std::abs(cross_track) > .10 || (!turning && std::abs(heading) > .18) ||
            ((turning || settle) && remaining > .10))
            return "move_deviation";
        const double goal = turning ? yaw : distance;
        const double advanced = turning ? std::copysign(1., yaw) * heading : ux * forward + uy * lateral;
        const double error = std::abs(goal) - advanced;
        if (settle || error <= std::min(turning ? 2 * rad : .025, .35 * std::abs(goal))) {
            if (!settle)
                settle = now;
            if (now - settle > 1.5)
                return "move_stalled";
            if (now - settle < .35 || !p.still)
                return nullptr;
            if (remaining > .06 || (turning && std::abs(degrees) > 5))
                return "move_deviation";
            if (turning || !yaw)
                return "move_done";
            turning = true;
            progress = now;
            best = settle = 0;
            return nullptr;
        }
        if (advanced < best - (turning ? .12 : .055))
            return "move_deviation";
        if (advanced > best + (turning ? .012 : .007)) {
            progress = now;
            best = advanced;
        }
        if (now - progress > 1.4)
            return "move_stalled";
        // Scale the approach speed as well as the cruise cap. Otherwise a
        // short move never reaches the cap and the speed control has no effect.
        if (turning) {
            const double rate = 1.4 * std::max(1., limits.angular / (17 * rad));
            velocity.omega = std::copysign(std::clamp(error * rate, .12, limits.angular), goal);
        } else {
            // SetVelocity takes current body axes. Remove measured yaw drift
            // so a diagonal command follows the requested initial direction.
            const double rate = 1.3 * std::max(1., limits.linear / .15);
            const double speed = std::clamp(error * rate, Gait::min_speed_m_s, limits.linear);
            velocity.vx = speed * (ux * std::cos(heading) + uy * std::sin(heading));
            velocity.vy = speed * (uy * std::cos(heading) - ux * std::sin(heading));
            velocity.limit(limits);
        }
        return nullptr;
    }
};
} // namespace
constexpr const char *low_marker_path = "/home/unitree/.cache/g1-low-released";
std::string boot_id() {
    std::ifstream f("/proc/sys/kernel/random/boot_id");
    std::string id;
    std::getline(f, id);
    return id;
}
void set_low_marker(bool low) {
    if (low) {
        std::ofstream f(low_marker_path, std::ios::trunc);
        f << boot_id() << "\n";
    } else {
        std::remove(low_marker_path);
    }
}
bool low_marker_valid() {
    std::ifstream f(low_marker_path);
    std::string id;
    std::getline(f, id);
    return !id.empty() && id == boot_id();
}
struct Gait::Worker {
    enum Action { idle, walk, jogging, select_ai, release_ai, release_standby, to_regular, to_low };
    int origin = -1;
    std::atomic<bool> handoff_done{false};
    enum Stability : unsigned { moving, stationary_only, stationary_level };
    std::atomic<Stability> stability{moving};
    std::atomic<Action> action{idle};
    std::atomic<bool> cancel{false}, exiting{false}, stationary{false};
    std::atomic<double> renewed{-INFINITY}, observed{-INFINITY}, measured{-INFINITY};
    std::atomic<double> hold_until{-INFINITY};
    std::atomic<double> remaining{0}, remaining_lateral{0}, degrees{0};
    std::atomic<Mode> mode{Mode{}};
    std::atomic<const char *> result{nullptr};
    // Confirmed low-level (released) state; persisted per boot so a service
    // restart keeps it while the motion RPC endpoints are silent.
    bool low_confirmed = false;
    // The runtime is the sole request producer. An occupied slot is not
    // reusable until the worker finishes braking or confirms the handoff.
    double requested = 0, distance = 0, lateral = 0, yaw = 0;
    SpeedLimits walk_limits;
    // Keep each input and its deadline together. The worker never waits for
    // a vendor RPC while holding either snapshot lock.
    struct Input {
        Velocity velocity;
        double stamp = -INFINITY;
    };
    std::mutex input_mutex, pose_mutex;
    Input input;
    Pose position;
    std::thread thread;
    void publish_pose(const Pose &pose, bool valid) {
        std::lock_guard<std::mutex> lock(pose_mutex);
        position = valid ? pose : Pose{};
        measured = position.stamp;
    }
    void read_pose(GaitState &s) {
        std::lock_guard<std::mutex> lock(pose_mutex);
        s.odometry = fresh(monotonic(), position.stamp, max_age);
        if (s.odometry) {
            s.x_m = position.x;
            s.y_m = position.y;
            s.yaw_deg = wrap(position.yaw) / rad;
        }
    }
    Input read_input() {
        std::lock_guard<std::mutex> lock(input_mutex);
        return input;
    }
    bool key_input(Velocity velocity, bool start) {
        std::lock_guard<std::mutex> lock(input_mutex);
        const double now = monotonic();
        if (start) {
            if (action != idle)
                return false;
            input = {velocity, now};
            return enqueue(jogging);
        }
        // This call cannot arm a new job or revive a cancelled/expired one.
        if (action != jogging || exiting || cancel)
            return false;
        if (!fresh(now, input.stamp, jog_lease)) {
            cancel = true;
            return false;
        }
        input = {velocity, now};
        return true;
    }
    Mode current() const {
        const double stamp = observed.load(), pose = measured.load();
        Mode m = mode.load();
        const double now = monotonic();
        if (!fresh(now, stamp, .80))
            return {};
        m.ready = m.ready && fresh(now, pose, max_age);
        return m;
    }
    bool enqueue(Action task, double d = 0, double angle = 0, int initial = -1, double side = 0,
                 SpeedLimits limits = {}) {
        if (action != idle || exiting)
            return false;
        const Mode m = current();
        if (((task == walk || task == jogging) && (!m.ready || !stationary)) || (task == select_ai && !m.low) ||
            (task == release_ai && !(m.ai && m.fsm == 1)) ||
            (task == release_standby && !(m.ai && (m.fsm == 0 || m.fsm == 1))))
            return false;
        const bool direct = task == to_regular || task == to_low;
        if (direct && (!m.known || (initial == -1 ? !m.low : (!m.ai || m.fsm != initial))))
            return false;
        origin = initial;
        stability = moving;
        handoff_done = false;
        cancel = false;
        renewed = direct ? monotonic() : -INFINITY;
        result = direct ? "handoff_wait_lease" : nullptr;
        remaining = distance = d;
        remaining_lateral = lateral = side;
        degrees = yaw = angle;
        walk_limits = limits;
        requested = monotonic();
        action = task;
        return true;
    }
    void finish(const char *reason) {
        result = reason;
        action = idle;
    }
    void handoff(Action task, Switcher &service, Loco &loco) {
        mode = Mode{};
        const Mode check = observe(service, loco);
        if (cancel || exiting || monotonic() - requested > .35)
            return finish("switch_cancelled");
        const bool allowed = task == select_ai ? check.low :
                             task == release_ai ? (check.ai && check.fsm == 1) :
                             (check.ai && (check.fsm == 0 || check.fsm == 1));
        if (!allowed)
            return finish("switch_rejected");
        // Never retry a mode-changing RPC, even on an ambiguous timeout.
        // Selection does not start locomotion, stand the robot up or claim motors.
        service.SetTimeout(task == release_standby ? 1.0f : .6f);
        if (cancel || exiting) {
            service.SetTimeout(rpc_timeout);
            return finish("switch_cancelled");
        }
        if (task == select_ai)
            service.SelectMode("ai");
        else
            service.ReleaseMode();
        service.SetTimeout(rpc_timeout);
        const auto deadline = monotonic() + 4;
        while (!exiting && monotonic() < deadline) {
            std::this_thread::sleep_for(100ms);
            const Mode m = observe(service, loco);
            if (task == select_ai ? m.ai : m.low) {
                mode = m;
                observed = monotonic();
                low_confirmed = task != select_ai;
                set_low_marker(low_confirmed);
                return finish(task == select_ai ? "service_restored" : "service_released");
            }
        }
        finish("switch_unconfirmed");
    }
    // Only this worker can issue vendor RPCs. Every edge is one-shot and
    // requires fresh observations of both its source and its destination.
    void direct_handoff(Action task, Switcher &service, Loco &loco, Odometry &odom) {
        const bool regular = task == to_regular;
        constexpr int low = -1, unknown = -2;
        int expected = origin, previous = unknown;
        bool starting_ai = false;
        // Before locked standing, the operator positions and supports the robot.
        // Evaluate level only in a confirmed standing FSM, never in low/0/1.
        const auto settled = [&]() {
            const auto feedback = stability.load();
            return (regular && (expected == 4 || expected == regular_fsm))
                ? feedback == stationary_level : feedback != moving;
        };
        double issued = requested, first_seen = -INFINITY, stable_since = -INFINITY;
        double next_check = 0;
        Mode m{};
        auto live = [&]() {
            return !cancel && !exiting && fresh(monotonic(), renewed.load(), lease);
        };
        auto fail = [&](const char *why) {
            handoff_done = false;
            finish(why);
        };
        while (!cancel && !exiting) {
            std::this_thread::sleep_for(10ms);
            const auto now = monotonic();
            if (now - requested > 32)
                return fail("transition_timeout");
            if (!live())
                return fail("transition_lease_lost");
            const bool valid = odom.update();
            publish_pose(odom.pose, valid);
            stationary = valid && odom.pose.still;
            if (!settled() || (regular && (!valid || !odom.pose.still)))
                stable_since = -INFINITY;
            if (now < next_check)
                continue;
            next_check = now + .09;
            m = observe(service, loco);
            mode = m;
            observed = monotonic();
            if (!live())
                return fail("transition_cancelled");
            if (now - issued > (expected == 4 ? 14. : 7.)) {
                if (regular && m.ai && m.fsm == 4 && stability.load() == stationary_only)
                    return fail("stand_not_level");
                if (regular && m.ai && m.fsm == regular_fsm && stability.load() == stationary_only)
                    return fail("balance_not_stable");
                return fail("transition_timeout");
            }
            // Service startup may briefly have no RPC endpoint. While waiting
            // for a confirmed response, no other command may be issued.
            if (!m.known || (m.ai && m.fsm < 0)) {
                first_seen = stable_since = -INFINITY;
                continue;
            }
            if (!m.low && !m.ai)
                return fail("unsupported_fsm");
            const int actual = m.low ? low : m.fsm;
            if (starting_ai) {
                if (m.low)
                    continue;
                if (actual != 0 && actual != 1 && actual != 4)
                    return fail("unsupported_fsm");
                starting_ai = false;
                expected = actual;
                previous = unknown;
                issued = now;
            }
            if (actual != expected) {
                if (actual == previous && !std::isfinite(first_seen))
                    continue;
                return fail("transition_rejected");
            }
            if (!std::isfinite(first_seen))
                first_seen = now;
            const bool need_odom = regular || actual == regular_fsm;
            if (regular && actual == 4)
                result = stability.load() == stationary_only ? "stand_level_wait" : "settle_stand";
            const bool still = settled() && (!need_odom || (valid && odom.pose.still &&
                                 fresh(monotonic(), odom.pose.stamp, max_age)));
            if (!still) {
                stable_since = -INFINITY;
                if (need_odom && !valid && now - first_seen > 1)
                    return fail("odometry_unavailable");
                continue;
            }
            if (!std::isfinite(stable_since))
                stable_since = now;
            const double dwell = (actual == 4 && regular) ? 8. :
                                 (actual == 1 ? 3. : actual == regular_fsm ? 2. : .35);
            if (now - first_seen < dwell || now - stable_since < (actual == 4 ? 1. : .32))
                continue;
            if (!live() || !settled())
                return fail("transition_cancelled");
            if ((regular && actual == regular_fsm) || (!regular && actual == low)) {
                m.ready = regular;
                mode = m;
                observed = monotonic();
                handoff_done = true;
                low_confirmed = !regular;
                set_low_marker(low_confirmed);
                return finish(regular ? "ready" : "low_level");
            }
            // Do not retry ambiguous transitions, start walking, or move back
            // into an earlier mode on timeout, operator cancellation or fault.
            int rc = -1;
            previous = actual;
            if (actual == low && regular) {
                result = "restoring_service";
                service.SetTimeout(.6f);
                if (live())
                    rc = service.SelectMode("ai");
                service.SetTimeout(rpc_timeout);
                starting_ai = true;
            } else if (actual == 1 && !regular) {
                result = "release_service";
                service.SetTimeout(.6f);
                if (live())
                    rc = service.ReleaseMode();
                service.SetTimeout(rpc_timeout);
                expected = low;
            } else {
                if (actual == 0 || (!regular && (actual == 4 || actual == regular_fsm))) {
                    result = "enter_damping";
                    expected = 1;
                } else if (regular && actual == 1) {
                    result = "stand_up";
                    expected = 4;
                } else if (regular && actual == 4) {
                    result = "enter_regular";
                    expected = regular_fsm;
                } else
                    return fail("unsupported_fsm");
                loco.SetTimeout(.35f);
                if (live() && (expected != regular_fsm || stability.load() == stationary_level))
                    rc = loco.SetFsmId(expected);
                loco.SetTimeout(rpc_timeout);
            }
            if (!live())
                return fail("transition_cancelled");
            if (rc != 0)
                return fail("transition_failed");
            if (expected == regular_fsm)
                result = "confirm_regular";
            if (!regular && expected == low)
                result = "confirm_low";
            issued = monotonic();
            first_seen = stable_since = -INFINITY;
        }
        fail("transition_cancelled");
    }
    bool sent = false;
    double stationary_after = -INFINITY;
    void brake(Loco &loco, const char *reason) {
        if (sent) {
            try {
                if (loco.StopMove() != 0)
                    reason = "stop_unconfirmed";
            } catch (...) {
                reason = "stop_unconfirmed";
            }
            sent = false;
        }
        // Do not reuse the pre-brake pose. After an ambiguous RPC let the
        // last bounded velocity expire before another move can be accepted.
        stationary_after = monotonic() + command_duration;
        stationary = false;
        finish(reason);
    }
    void loop(Loco &loco) {
        Switcher service;
        service.SetTimeout(rpc_timeout);
        service.Init();
        Odometry odom;
        dds::topic::Topic<Sport> topic{odom.domain, "rt/sportmodestate"};
        dds::sub::DataReader<Sport> sport{odom.sub, topic,
            odom.sub.default_datareader_qos() << dds::core::policy::History::KeepLast(1)};
        Mode m;
        double checked = -INFINITY;
        double regular_seen = -INFINITY, live_regular = -INFINITY;
        bool unanswered = false;
        low_confirmed = low_marker_valid();
        Walk path{};
        bool driving = false;
        while (!exiting) {
            std::this_thread::sleep_for(10ms);
            const auto job = action.load();
            if (job == to_regular || job == to_low || job == select_ai || job == release_ai ||
                job == release_standby) {
                regular_seen = live_regular = hold_until = -INFINITY;
                unanswered = false;
                if (low_confirmed) {
                    low_confirmed = false;
                    set_low_marker(false);
                }
            }
            if (job == to_regular || job == to_low) {
                direct_handoff(job, service, loco, odom);
                checked = -INFINITY;
                continue;
            }
            if (job == select_ai || job == release_ai || job == release_standby) {
                handoff(job, service, loco);
                checked = -INFINITY;
                continue;
            }
            const bool motion = job == walk || job == jogging;
            if (motion && cancel) {
                brake(loco, "move_stopped");
                driving = false;
                continue;
            }
            const double poll_period = unanswered ? .35 : (motion ? .10 : (m.ai ? .25 : .50));
            if (monotonic() - checked >= poll_period || (motion && !driving)) {
                m = observe(service, loco, &unanswered);
                checked = monotonic();
                if (!unanswered) {
                    regular_seen = m.ai && m.fsm == regular_fsm ? checked : -INFINITY;
                    if (m.known && low_confirmed != m.low) {
                        low_confirmed = m.low;
                        set_low_marker(m.low);
                    }
                }
            }
            // A missed query can preserve an existing hold only with fresh
            // independent FSM feedback. It never authorizes motion or entry.
            for (const auto &sample : sport.take()) {
                live_regular = -INFINITY;
                if (!sample.info().valid())
                    continue;
                const auto sent = sample.info().timestamp();
                const double age = std::chrono::duration<double>(
                    std::chrono::system_clock::now().time_since_epoch()).count()
                    - (sent.sec() + sent.nanosec() * 1.e-9);
                if (age < -.005 || age >= .25)
                    continue;
                if (sample.data().fsm_id() == regular_fsm)
                    live_regular = monotonic() - std::max(0., age);
                else {
                    regular_seen = -INFINITY;
                    live_regular = -INFINITY;
                    if (m.ai && m.fsm == regular_fsm)
                        m.fsm = -1;
                }
            }
            hold_until = unanswered ? std::min(regular_seen + 1.5, live_regular + .25) : -INFINITY;
            // If an RPC query briefly timed out under load while live
            // rt/sportmodestate still confirms FSM 501, preserve known/fsm
            // instead of flashing mode_unknown / mobile_ready=false.
            if (unanswered && monotonic() < hold_until.load()) {
                m.known = true;
                m.ai = true;
                m.low = false;
                m.fsm = regular_fsm;
            }
            // A confirmed release (low-level / debug mode) stays valid while
            // the motion services stop answering RPC: the MCU keeps accepting
            // rt/lowcmd, so do not fall back to mode_unknown on timeout.
            if (unanswered && low_confirmed) {
                m.known = true;
                m.ai = false;
                m.low = true;
                m.fsm = -1;
            }
            const bool valid = odom.update();
            publish_pose(odom.pose, valid);
            // Merely observing the service never changes its FSM.
            m.ready = m.ai && m.fsm == regular_fsm && valid;
            stationary = valid && odom.pose.still && odom.pose.stamp > stationary_after;
            mode = m;
            observed = checked;
            if (!motion)
                continue;
            auto stop = [&](const char *why) {
                brake(loco, why);
                driving = false;
            };
            const auto now = monotonic();
            const double tick = renewed.load();
            if (cancel || exiting || now - std::max(tick, requested) >= lease) {
                stop("move_stopped");
                continue;
            }
            if (!m.ready) {
                stop(valid ? "gait_lost" : "odometry_invalid");
                continue;
            }
            if (!driving && !odom.pose.still) {
                stop("not_stationary");
                continue;
            }
            if (tick < requested)
                continue; // Require a writer renewal after acceptance.
            if (!driving) {
                path = Walk{odom.pose, distance, lateral, yaw * rad, now, now, walk_limits};
                driving = true;
            }
            if (job == walk) {
                double x = 0, y = 0, angle = 0;
                const char *reason = path.step(odom.pose, now, x, y, angle);
                remaining = x;
                remaining_lateral = y;
                degrees = angle;
                if (reason) {
                    stop(reason);
                    continue;
                }
            }
            if (now < path.next_write)
                continue;
            // Only a new directional input extends the jog deadline. Reserve
            // one RPC timeout for transport, shortening the final pulse.
            const Input key = job == jogging ? read_input() : Input{};
            const auto &v = job == jogging ? key.velocity : path.velocity;
            const double deadline = key.stamp + jog_lease;
            const double writer_deadline = renewed.load() + lease;
            const double send_at = monotonic();
            if (exiting || cancel || send_at >= writer_deadline || !current().ready ||
                (job == jogging && send_at >= deadline)) {
                stop("move_stopped");
                continue;
            }
            double pulse = command_duration;
            if (job == jogging)
                pulse = std::min(pulse, std::min(writer_deadline, deadline) - send_at - rpc_timeout);
            if ((v.vx || v.vy || v.omega) && (pulse < .05 || send_at + pulse > writer_deadline))
                continue;
            path.next_write = send_at + .05;
            sent = true; // An RPC timeout can still mean a velocity reached the robot.
            if (loco.SetVelocity(v.vx, v.vy, v.omega, static_cast<float>(pulse)) != 0)
                stop("velocity_failed");
        }
        brake(loco, "move_stopped");
    }
    void run() noexcept {
        try {
            Loco loco;
            loco.SetTimeout(rpc_timeout);
            loco.Init();
            try {
                loop(loco);
            } catch (...) {
                exiting = true;
                mode = Mode{};
                brake(loco, "gait_worker_failed");
            }
        } catch (...) {
            exiting = true;
            mode = Mode{};
            finish("gait_worker_failed");
        }
    }
};
Gait::Gait() : worker_(std::make_unique<Worker>()) {
    worker_->thread = std::thread(&Worker::run, worker_.get());
}
Gait::~Gait() {
    worker_->exiting = true;
    worker_->thread.join();
}
GaitState Gait::status() {
    GaitState s;
    const auto task = worker_->action.load();
    if (task == Worker::select_ai || task == Worker::release_ai || task == Worker::release_standby) {
        s.switching = true;
        s.reason = "switching";
        return s;
    }
    const Mode m = worker_->current();
    s.ai = m.ai;
    worker_->read_pose(s);
    s.still = s.odometry && worker_->stationary;
    s.handoff_done = task == Worker::idle && worker_->handoff_done;
    s.known = m.known;
    s.low = m.low;
    s.sdk_authority = !worker_->exiting && ((m.known && m.ai && m.fsm == regular_fsm) ||
                      ((!m.known || (m.ai && m.fsm < 0)) && monotonic() < worker_->hold_until.load()));
    s.ready = m.ready && s.odometry;
    s.fsm = m.fsm;
    s.jogging = task == Worker::jogging;
    s.moving = task == Worker::walk || s.jogging;
    s.remaining_m = worker_->remaining;
    s.remaining_lateral_m = worker_->remaining_lateral;
    s.remaining_deg = worker_->degrees;
    const char *why = worker_->result;
    const std::string previous = why ? why : "";
    if (task == Worker::to_regular || task == Worker::to_low) {
        s.switching = true;
        s.ready = false;
        s.reason = previous.empty() ? "switching" : previous;
    } else if (s.moving)
        s.reason = "moving";
    else if (previous.find("transition_") == 0 || previous == "unsupported_fsm" ||
             previous == "stand_not_level" || previous == "balance_not_stable" || previous == "odometry_unavailable" ||
             previous == "switch_unconfirmed" || previous == "switch_rejected" ||
             previous == "switch_cancelled" || previous == "stop_unconfirmed" || previous == "gait_worker_failed")
        s.reason = previous;
    else if (!m.known)
        s.reason = "mode_unknown";
    else if (m.low)
        s.reason = previous == "service_released" ? previous : "low_level";
    else if (m.fsm != regular_fsm)
        s.reason = "fsm_not_ready";
    else if (!m.ready)
        s.reason = "odometry_unavailable";
    else
        s.reason = !previous.empty() && previous != "service_restored" ? previous : "ready";
    return s;
}
bool Gait::move(double distance_m, double yaw_deg, double lateral_m, double speed_m_s, double turn_deg_s) {
    return valid_speed(speed_m_s, turn_deg_s) &&
           std::hypot(distance_m, lateral_m) <= 1 && std::abs(yaw_deg) <= 90 &&
           (distance_m != 0 || lateral_m != 0 || yaw_deg != 0) &&
           worker_->enqueue(Worker::walk, distance_m, yaw_deg, -1, lateral_m, {speed_m_s, turn_deg_s * rad});
}
bool Gait::jog(int forward, int left, int turn, bool start, double speed_m_s, double turn_deg_s) {
    if (!valid_speed(speed_m_s, turn_deg_s) ||
        forward < -1 || forward > 1 || left < -1 || left > 1 || turn < -1 || turn > 1 ||
        (!forward && !left && !turn))
        return false;
    const SpeedLimits limits{speed_m_s, turn_deg_s * rad};
    Velocity velocity{limits.linear * forward, limits.linear * left, limits.angular * turn};
    velocity.limit(limits);
    return worker_->key_input(velocity, start);
}
void Gait::renew() {
    const auto job = worker_->action.load();
    if (job == Worker::walk || job == Worker::jogging) {
        const double now = monotonic();
        if (now - std::max(worker_->requested, worker_->renewed.load()) >= lease)
            worker_->cancel = true;
        else
            worker_->renewed = now;
    }
}
bool Gait::transition(bool regular, int initial_fsm) {
    return worker_->enqueue(regular ? Worker::to_regular : Worker::to_low, 0, 0, initial_fsm);
}
void Gait::renew_transition(bool still, bool level) {
    const auto job = worker_->action.load();
    if (job != Worker::to_regular && job != Worker::to_low)
        return;
    const auto now = monotonic();
    if (!fresh(now, worker_->renewed.load(), lease))
        worker_->cancel = true;
    else {
        worker_->stability = !still ? Worker::moving :
                             level ? Worker::stationary_level : Worker::stationary_only;
        worker_->renewed = now;
    }
}
void Gait::stop() { worker_->cancel = true; }
bool Gait::restore() { return worker_->enqueue(Worker::select_ai); }
bool Gait::release() { return worker_->enqueue(Worker::release_ai); }
bool Gait::release_standby() { return worker_->enqueue(Worker::release_standby); }
} // namespace g1
