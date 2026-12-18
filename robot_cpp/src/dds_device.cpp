// Use the Unitree SDK2 IDL with Cyclone's typed reader. SDK channel callbacks
// expose only the payload, so they cannot validate the DDS source timestamp.
#include "g1/device.hpp"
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
class Dds final : public Device {
    dds::domain::DomainParticipant domain{0};
    dds::sub::Subscriber subscriber{domain};
    dds::pub::Publisher publisher{domain};
    Reader<LowState_> state = reader<LowState_>(domain, subscriber, "rt/lowstate");
    Reader<BmsState_> bms = reader<BmsState_>(domain, subscriber, "rt/lf/bmsstate");
    std::array<Reader<MotorStates_>, 2> hands{
        {reader<MotorStates_>(domain, subscriber, "rt/brainco/left/state"),
         reader<MotorStates_>(domain, subscriber, "rt/brainco/right/state")}};
    // DDS discovery is established at startup. No write is possible before activation.
    Sender<LowCmd_> arms = writer<LowCmd_>(domain, publisher, "rt/lowcmd");
    std::array<Sender<MotorCmds_>, 2> digits{{writer<MotorCmds_>(domain, publisher, "rt/brainco/left/cmd"),
                                              writer<MotorCmds_>(domain, publisher, "rt/brainco/right/cmd")}};
    Reading sample;
    LowCmd_ cmd{};
    bool enabled = false, seen = false;
    uint8_t machine = 0;
    uint32_t tick = 0;
    int64_t previous_ns = 0;
    double previous_take = -INFINITY;
    double battery_t = -INFINITY, last_hand = -INFINITY;

  public:
    bool simulation() const override { return false; }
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
            if (s.mode_pr() != 0 || (enabled && machine != s.mode_machine()) || s.crc() != crc(s))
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
        unitree::robot::b2::MotionSwitcherClient switcher;
        switcher.SetTimeout(1.0f);
        switcher.Init();
        std::string form, name;
        if (!authorized() || switcher.CheckMode(form, name) != 0)
            return false;
        if (name.empty())
            return authorized();
        if (!authorized() || switcher.ReleaseMode() != 0)
            return false;
        // Never repeat a release after an ambiguous result, or across a change of authority.
        for (unsigned i = 0; i < 10; i++) {
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
            if (!authorized() || switcher.CheckMode(form, name) != 0)
                return false;
            if (name.empty())
                return authorized();
        }
        return false;
    }
    bool activate() override {
        if (enabled || !seen || !fresh(monotonic(), sample.body.stamp, .1))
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
    bool write(Output &out, WriteTrace &trace) override {
        double t = monotonic();
        trace.stage = "driver_disabled";
        if (!enabled)
            return false;
        trace.stage = "arm_feedback_expired";
        if (!fresh(t, sample.body.stamp, .1))
            return false;
        trace.stage = "arm_command_bounds";
        auto positions = bounded_arm_command(sample.body.q, out.q, out.effort);
        if (!positions)
            return false;
        out.q = *positions;
        for (size_t i = 0; i < out.q.size(); i++) {
            auto &m = cmd.motor_cmd()[15 + i];
            m.q(out.q[i]);
            m.tau(out.effort[i]);
            m.dq(0);
        }
        cmd.crc(crc(cmd));
        if (!(monotonic() < out.valid_until)) {
            trace.stage = "command_expired";
            trace.expired_before_send = true;
            return false;
        }
        trace.stage = "arm_dds";
        try {
            arms.write(cmd);
        } catch (const dds::core::TimeoutError &) {
            trace.stage = "arm_dds_timeout";
            trace.transport_timeout = true;
            return false;
        }
        trace.arm_published = true;
        trace.stage = "arm_write_timeout";
        if (monotonic() - t >= .020) {
            trace.late_completion = true;
            return false;
        }
        if (out.hands && (out.source == "vision" || out.source == "api") && t - last_hand >= .01) {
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
                    h.cmds()[j].q(out.hands->at(i)[j]);
                    h.cmds()[j].dq(1.);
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
