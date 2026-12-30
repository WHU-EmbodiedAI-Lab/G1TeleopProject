// Use the Unitree SDK2 IDL with Cyclone's typed reader. SDK channel callbacks
// expose only the payload, so they cannot validate the DDS source timestamp.
#include "g1/device.hpp"
#include "g1/manual_joints.hpp"
#include <dds/dds.hpp>
#include <linux/sched.h>
#include <unitree/robot/channel/channel_factory.hpp>
#include <unitree/robot/b2/motion_switcher/motion_switcher_client.hpp>
#include <thread>
#include <unitree/idl/hg/LowState_.hpp>
#include <unitree/idl/hg/LowCmd_.hpp>
#include <unitree/idl/hg/BmsState_.hpp>
#include <unitree/idl/go2/MotorStates_.hpp>
#include <unitree/idl/go2/MotorCmds_.hpp>
#include <atomic>
#include <chrono>
#include <cstring>
#include <cstdlib>
#include <regex>
#include <stdexcept>

namespace g1 {
namespace {
using namespace unitree_hg::msg::dds_;
using unitree_go::msg::dds_::MotorCmds_;
using unitree_go::msg::dds_::MotorStates_;
template <typename T> using Reader = dds::sub::DataReader<T>;
template <typename T> using Sender = dds::pub::DataWriter<T>;
template <typename T>
Reader<T> reader(dds::domain::DomainParticipant &domain, dds::sub::Subscriber &sub,
                 const std::string &topic) {
    auto qos = sub.default_datareader_qos();
    qos << dds::core::policy::History::KeepLast(1);
    return Reader<T>(sub, dds::topic::Topic<T>(domain, topic), qos);
}
template <typename T>
Sender<T> writer(dds::domain::DomainParticipant &domain, dds::pub::Publisher &pub, const std::string &topic) {
    auto qos = pub.default_datawriter_qos();
    qos << dds::core::policy::History::KeepLast(1)
        << dds::core::policy::Reliability::Reliable(dds::core::Duration(0, 10000000));
    return Sender<T>(pub, dds::topic::Topic<T>(domain, topic), qos);
}
template <class T> uint32_t crc(const T &data) {
    static_assert(sizeof(T) % 4 == 0);
    uint32_t c = 0xffffffff;
    for (size_t i = 0; i < sizeof(T) - 4; i += 4) {
        uint32_t w;
        std::memcpy(&w, reinterpret_cast<const unsigned char *>(&data) + i, 4);
        c ^= w;
        for (unsigned bit = 0; bit < 32; bit++)
            c = (c << 1) ^ ((c >> 31) ? 0x04c11db7u : 0u);
    }
    return c;
}
template <class Info> int64_t source_ns(const Info &info) {
    auto ts = info.timestamp();
    if (ts.sec() <= 0 || ts.sec() > 9223372035LL || ts.nanosec() >= 1000000000)
        return 0;
    return ts.sec() * 1000000000LL + ts.nanosec();
}
double source_stamp(int64_t stamp) {
    using namespace std::chrono;
    const auto now = monotonic();
    const int64_t age = duration_cast<nanoseconds>(system_clock::now().time_since_epoch()).count() - stamp;
    if (age < -5000000 || age >= 100000000)
        return -INFINITY;
    return now - std::max<int64_t>(0, age) * 1.e-9;
}
// Recheck the wire value using the most recent 250 Hz observation, including
// repeats of a 30 Hz target. On exit capture the measured pose once, then
// leave those positions untouched by subsequent upper-body writes.
bool set_lower(LowCmd_ &packet, const Frame &frame, const Output &out) {
    if (!frame.joints || (out.lower && out.source != "manual"))
        return false;
    for (int i = 0; i < 15; ++i) {
        const double measured = (*frame.joints)[i];
        const double lo = manual_from_deg(i, manual_joints[i].min_deg);
        const double hi = manual_from_deg(i, manual_joints[i].max_deg);
        const double q = out.lower ? (*out.lower)[i] : std::clamp(measured, lo, hi);
        if (!(lo <= q && q <= hi && std::abs(q - measured) <= .12))
            return false;
        // All 15 ranges include zero. Round inward at a slider endpoint.
        float wire = static_cast<float>(q);
        if (wire < lo || wire > hi)
            wire = std::nextafter(wire, 0.f);
        if (!(lo <= wire && wire <= hi && std::abs(wire - measured) <= .12))
            return false;
        packet.motor_cmd()[i].q(wire);
        if (out.lower)
            packet.motor_cmd()[i].mode(1);
    }
    return true;
}
class Dds final : public Device {
    dds::domain::DomainParticipant domain{0};
    dds::sub::Subscriber subscriber{domain};
    dds::pub::Publisher publisher{domain};
    Reader<LowState_> state = reader<LowState_>(domain, subscriber, "rt/lowstate");
    Reader<BmsState_> bms = reader<BmsState_>(domain, subscriber, "rt/lf/bmsstate");
    std::array<Reader<MotorStates_>, 2> hands{
        {reader<MotorStates_>(domain, subscriber, "rt/brainco/left/state"),
         reader<MotorStates_>(domain, subscriber, "rt/brainco/right/state")}};
    // Distinct writers and packets: Arm SDK must not inherit low-level enables or gains.
    Sender<LowCmd_> arms = writer<LowCmd_>(domain, publisher, "rt/lowcmd");
    Sender<LowCmd_> arm_sdk = writer<LowCmd_>(domain, publisher, "rt/arm_sdk");
    std::array<Sender<MotorCmds_>, 2> digits{{writer<MotorCmds_>(domain, publisher, "rt/brainco/left/cmd"),
                                              writer<MotorCmds_>(domain, publisher, "rt/brainco/right/cmd")}};
    Reading sample;
    LowCmd_ cmd{};
    bool enabled = false, seen = false, lower_active = false;
    std::atomic_bool sdk_active{false};
    uint8_t machine = 0;
    uint32_t tick = 0;
    int64_t previous_ns = 0;
    double previous_take = -INFINITY;
    double battery_t = -INFINITY, last_hand = -INFINITY;
    Gait gait_;

  public:
    bool simulation() const override { return false; }
    Gait *gait() override { return &gait_; }
    std::optional<Reading> poll() override {
        for (const auto &x : bms.take())
            if (x.info().valid() && x.data().soc() <= 100) {
                battery_t = monotonic();
                sample.body.battery = x.data().soc();
            }
        if (!fresh(monotonic(), battery_t, 3))
            sample.body.battery.reset();
        for (int i = 0; i < 2; i++)
            for (const auto &x : hands[i].take())
                if (x.info().valid()) {
                    const auto &motors = x.data().states();
                    bool valid = motors.size() == 6;
                    for (size_t j = 0; j < 6 && valid; j++) {
                        double q = motors[j].q();
                        valid = q >= 0 && q <= 1;
                        sample.fingers[i][j] = q;
                    }
                    const auto ns = valid ? source_ns(x.info()) : 0;
                    sample.hand_stamp[i] = valid ? source_stamp(ns) : -INFINITY;
                    if (!std::isfinite(sample.hand_stamp[i])) {
                        sample.finger_data[i].reset();
                        continue;
                    }
                    if (!sample.finger_data[i])
                        sample.finger_data[i].emplace();
                    auto &extra = *sample.finger_data[i];
                    extra.source_ns = ns;
                    for (size_t j = 0; j < motors.size(); ++j) {
                        const auto &m = motors[j];
                        extra.dq[j] = m.dq();
                        extra.ddq[j] = m.ddq();
                        extra.tau_est[j] = m.tau_est();
                        extra.q_raw[j] = m.q_raw();
                        extra.dq_raw[j] = m.dq_raw();
                        extra.ddq_raw[j] = m.ddq_raw();
                        extra.mode[j] = m.mode();
                        extra.temperature[j] = m.temperature();
                        extra.lost[j] = m.lost();
                        extra.reserve[j] = m.reserve();
                    }
                }
        for (const auto &x : state.take()) {
            if (!x.info().valid())
                continue;
            const auto &s = x.data();
            auto ns = source_ns(x.info());
            double stamp = source_stamp(ns);
            if (!std::isfinite(stamp) || ns < previous_ns)
                throw std::runtime_error("feedback_source_time");
            if (previous_ns == ns)
                continue;
            previous_ns = ns;
            const auto taken = monotonic();
            const bool continuous = fresh(taken, previous_take, .1);
            previous_take = taken;
            if (!continuous)
                continue; // Ignore initial DDS backlog and the first frame after a gap.
            if (seen && tick == s.tick())
                continue;
            if (seen && (uint32_t(s.tick() - tick) > 0x7fffffff || stamp <= sample.body.stamp))
                throw std::runtime_error("feedback_out_of_order");
            if (s.mode_pr() != 0 || ((enabled || sdk_active) && machine != s.mode_machine()) ||
                s.crc() != crc(s))
                throw std::runtime_error("feedback_invalid");
            std::array<double, 29> joints;
            Arm q, dq;
            for (size_t i = 0; i < joints.size(); i++) {
                const auto &m = s.motor_state()[i];
                if (m.motorstate() || !std::isfinite(m.q()) || !std::isfinite(m.dq()))
                    throw std::runtime_error("motor_feedback_invalid");
                joints[i] = m.q();
                if (i >= 15) {
                    q[i - 15] = m.q();
                    dq[i - 15] = m.dq();
                }
            }
            if (!valid_arm(q))
                throw std::runtime_error("arm_feedback_out_of_range");
            auto r = s.imu_state().rpy();
            for (double f : r)
                if (!std::isfinite(f))
                    throw std::runtime_error("invalid_imu");
            sample.body.joints = joints;
            sample.body.q = q;
            sample.body.dq = dq;
            sample.body.rpy = std::array<double, 3>{r[0], r[1], r[2]};
            sample.body.stamp = stamp;
            if (!sample.joint_data)
                sample.joint_data.emplace();
            auto &extra = *sample.joint_data;
            extra.source_ns = ns;
            extra.tick = s.tick();
            extra.version = s.version();
            extra.mode_pr = s.mode_pr();
            extra.mode_machine = s.mode_machine();
            extra.quaternion = s.imu_state().quaternion();
            extra.gyroscope = s.imu_state().gyroscope();
            extra.accelerometer = s.imu_state().accelerometer();
            extra.imu_temperature = s.imu_state().temperature();
            for (size_t i = 0; i < joints.size(); ++i) {
                const auto &m = s.motor_state()[i];
                extra.dq[i] = m.dq();
                extra.ddq[i] = m.ddq();
                extra.tau_est[i] = m.tau_est();
                extra.voltage[i] = m.vol();
                extra.temperature[i] = m.temperature();
                extra.mode[i] = m.mode();
                extra.status[i] = m.motorstate();
                extra.sensor[i] = m.sensor();
                extra.reserve[i] = m.reserve();
            }
            machine = s.mode_machine();
            tick = s.tick();
            seen = true;
        }
        return seen ? std::optional<Reading>(sample) : std::nullopt;
    }
    bool prepare(const std::function<bool()> &authorized) override {
        const auto initial = gait_.status();
        if (sdk_active || initial.switching || !authorized() || !initial.known)
            return false;
        if (initial.low)
            return authorized();
        // Allow direct Vision Pro teleop start from zero-torque (FSM 0) or damp (FSM 1),
        // serialized through Gait's RPC worker so GaitState is updated before write() runs.
        // Never release an active standing or walking controller (FSM 4 / 501).
        if (!(initial.ai && (initial.fsm == 0 || initial.fsm == 1)))
            return false;
        if (!gait_.release_standby())
            return false;
        while (gait_.status().switching) {
            if (!authorized()) {
                gait_.stop();
                return false;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
        const auto after = gait_.status();
        return authorized() && after.known && after.low && !after.switching;
    }
    bool activate_arms_only() override {
        if (!activate())
            return false;
        for (int i = 0; i < 15; ++i)
            cmd.motor_cmd()[i].mode(0);
        return true;
    }
    bool activate() override {
        if (enabled || sdk_active || gait_.status().switching || !seen ||
            !fresh(monotonic(), sample.body.stamp, .1))
            return false;
        cmd.mode_pr(0);
        cmd.mode_machine(machine);
        for (size_t i = 0; i < 29; i++) {
            auto &m = cmd.motor_cmd()[i];
            bool wrist = (i >= 19 && i <= 21) || i >= 26;
            m.mode(1);
            m.q(sample.body.joints->at(i));
            m.dq(0);
            m.tau(0);
            m.kp(wrist ? 40 : (i == 4 || i == 10 || i >= 15) ? 80 : 300);
            m.kd(wrist ? 1.5 : 3);
        }
        return enabled = true;
    }
    bool disarm_low() override {
        if (!enabled || sdk_active)
            return false;
        enabled = false;
        lower_active = false;
        cmd = LowCmd_{};
        return true;
    }
    bool write(Output &out, WriteTrace &trace) override {
        double t = monotonic();
        trace.stage = "driver_disabled";
        const auto gait = gait_.status();
        if (!seen || gait.switching || (out.arm_sdk ? enabled : (!enabled || sdk_active || (gait.known && !gait.low))))
            return false;
        trace.stage = "arm_feedback_expired";
        if (!fresh(t, sample.body.stamp, .1))
            return false;
        trace.stage = "arm_command_bounds";
        auto positions = bounded_arm_command(sample.body.q, out.q, out.effort);
        if (!positions)
            return false;
        out.q = *positions;
        LowCmd_ packet{};
        if (out.waist && (!out.arm_sdk || out.lower))
            return false;
        if (out.arm_sdk) {
            trace.stage = "arm_sdk_authority";
            if (out.lower ||
                (out.source != "manual" && out.source != "hold" && out.source != "vision" && out.source != "return") ||
                !(out.arm_weight >= 0 && out.arm_weight <= 1))
                return false;
            if (out.arm_weight > 0 && !gait.sdk_authority)
                return false;
            // The G1-29 high-level SDK blends 14 arms + 3 waist axes with
            // slot 29. Never populate the twelve leg slots on this topic.
            if (out.waist && out.arm_weight > 0) {
                trace.stage = "waist_command_bounds";
                if (!sample.body.joints)
                    return false;
                for (int k = 0; k < 3; ++k) {
                    const int id = 12 + k;
                    const auto &axis = manual_joints[id];
                    const double measured = sample.body.joints->at(id);
                    const double raw = out.waist->at(k);
                    if (!std::isfinite(raw) || !std::isfinite(measured))
                        return false;
                    const double lo = manual_from_deg(id, axis.min_deg);
                    const double hi = manual_from_deg(id, axis.max_deg);
                    // Soft-clamp within the 0.12 rad step window and URDF limits
                    // so a waist tracking warning never causes a hard writer fault.
                    const double clamped = std::clamp(std::clamp(raw, measured - .115, measured + .115), lo, hi);
                    float target = static_cast<float>(clamped);
                    if (target < lo || target > hi)
                        target = std::nextafter(target, 0.f);
                    const double deg = manual_to_deg(id, target);
                    if (!(deg >= axis.min_deg && deg <= axis.max_deg &&
                          std::abs(target - measured) <= .12))
                        return false;
                    auto &waist = packet.motor_cmd()[id];
                    waist.q(target);
                    waist.dq(0.f);
                    waist.tau(0.f);
                    // Match the G1-29 regular gait controller's waist gains
                    // (observed on rt/lowcmd) throughout the SDK blend.
                    waist.kp(200.f);
                    waist.kd(5.f);
                }
            }
            packet.motor_cmd()[29].q(static_cast<float>(out.arm_weight));
        } else {
            packet = cmd;
            trace.stage = "lower_command_bounds";
            if ((out.lower || lower_active) && !set_lower(packet, sample.body, out))
                return false;
        }
        for (size_t i = 0; i < out.q.size(); i++) {
            auto &m = packet.motor_cmd()[15 + i];
            m.q(out.q[i]);
            m.tau(out.effort[i]);
            m.dq(0);
            if (out.arm_sdk) {
                m.kp(i % 7 >= 4 ? 40.f : 60.f);
                m.kd(1.5f);
            }
        }
        if (!out.arm_sdk)
            packet.crc(crc(packet));
        if (!(monotonic() < out.valid_until)) {
            trace.stage = "command_expired";
            trace.expired_before_send = true;
            return false;
        }
        trace.stage = out.arm_sdk ? "arm_sdk_dds" : "arm_dds";
        try {
            if (out.arm_sdk) {
                // A transport timeout can be ambiguous. Require a successful
                // zero-weight write before a later low-level activation.
                if (out.arm_weight > 0)
                    sdk_active = true;
                arm_sdk.write(packet);
                sdk_active = out.arm_weight > 0;
            } else {
                if (out.lower)
                    lower_active = true;
                arms.write(packet);
                cmd = packet;
                if (lower_active && !out.lower) {
                    for (int i = 0; i < 15; ++i)
                        trace.frozen_lower[i] = cmd.motor_cmd()[i].q();
                    trace.froze_lower = true;
                }
                lower_active = out.lower.has_value();
            }
        } catch (const dds::core::TimeoutError &) {
            trace.stage = out.arm_sdk ? "arm_sdk_dds_timeout" : "arm_dds_timeout";
            trace.transport_timeout = true;
            return false;
        }
        trace.arm_published = true;
        trace.stage = "arm_write_timeout";
        if (monotonic() - t >= .020) {
            trace.late_completion = true;
            return false;
        }
        if (out.hands && (out.source == "vision" || out.source == "api" || out.source == "manual" ||
                          out.source == "return") &&
            t - last_hand >= .01) {
            // Leave room for the first DDS call (10 ms maximum blocking time) before
            // committing to the pair. A partial publication still requires a stop.
            const double before_hands = monotonic();
            if (!(before_hands + .010 < out.valid_until) || before_hands - t >= .010) {
                out.hands.reset();
                return monotonic() - t < .020;
            }
            trace.stage = "hand_feedback_expired";
            if (!sample.filter_hands(out, monotonic()))
                return false;
            if (!out.hands) {
                trace.stage = "device_write_timeout";
                return monotonic() - t < .020;
            }
            trace.stage = "hand_command_bounds";
            for (const auto &hand : *out.hands)
                for (double v : hand)
                    if (!(v >= 0 && v <= 1))
                        return false;
            for (int i = 0; i < 2; i++) {
                trace.stage = i == 0 ? "left_hand_dds" : "right_hand_dds";
                MotorCmds_ h;
                h.cmds().resize(6);
                for (size_t j = 0; j < 6; j++) {
                    const bool stop = out.finger_stops & (1u << (6*i+j));
                    // The bridge consumes the paired mode/sentinel. Older
                    // gates reject negative speed instead of targeting q.
                    h.cmds()[j].mode(stop ? 0x53 : 0);
                    h.cmds()[j].q(stop ? 0.f : out.hands->at(i)[j]);
                    h.cmds()[j].dq(stop ? -1.f : 1.f);
                }
                if (!(monotonic() < out.valid_until)) {
                    trace.stage = "hand_command_expired";
                    if (trace.hands_published)
                        return false;
                    out.hands.reset();
                    return monotonic() - t < .020;
                }
                digits[i].write(h);
                ++trace.hands_published;
            }
            last_hand = t;
        }
        trace.stage = "device_write_timeout";
        trace.late_completion = monotonic() - t >= .020;
        return !trace.late_completion;
    }
};
} // namespace
std::unique_ptr<Device> dds_device(const std::string &nic) {
    if (!std::regex_match(nic, std::regex("[[:alnum:]_.-]{1,15}")))
        throw std::runtime_error("invalid_interface");
    unitree::robot::ChannelFactory::Instance()->Init(0, nic);
    return std::make_unique<Dds>();
}
} // namespace g1
