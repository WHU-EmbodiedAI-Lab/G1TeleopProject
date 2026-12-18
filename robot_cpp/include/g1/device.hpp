#pragma once
#include "g1/control.hpp"
#include <memory>

namespace g1 {
// Fixed-size copies of the DDS fields used only by the recorder. A missing
// optional indicates that the device did not supply this telemetry.
struct JointTelemetry {
    std::int64_t source_ns{};
    std::uint32_t tick{};
    std::array<std::uint32_t, 2> version{};
    std::uint8_t mode_pr{}, mode_machine{};
    std::array<float, 4> quaternion{};
    std::array<float, 3> gyroscope{}, accelerometer{};
    std::int16_t imu_temperature{};
    std::array<float, 29> dq{}, ddq{}, tau_est{}, voltage{};
    std::array<std::array<std::int16_t, 2>, 29> temperature{};
    std::array<std::uint8_t, 29> mode{};
    std::array<std::uint32_t, 29> status{};
    std::array<std::array<std::uint32_t, 2>, 29> sensor{};
    std::array<std::array<std::uint32_t, 4>, 29> reserve{};
};
struct FingerTelemetry {
    std::int64_t source_ns{};
    std::array<float, 6> dq{}, ddq{}, tau_est{}, q_raw{}, dq_raw{}, ddq_raw{};
    std::array<std::uint8_t, 6> mode{}, temperature{};
    std::array<std::uint32_t, 6> lost{};
    std::array<std::array<std::uint32_t, 2>, 6> reserve{};
};
struct Reading {
    Frame body;
    std::array<Fingers, 2> fingers{};
    std::array<double, 2> hand_stamp{{-INFINITY, -INFINITY}};
    std::optional<JointTelemetry> joint_data{};
    std::array<std::optional<FingerTelemetry>, 2> finger_data{};
    bool hands_valid(double now, double ttl = .15) const {
        return fresh(now, hand_stamp[0], ttl) && fresh(now, hand_stamp[1], ttl);
    }
    // Use the same policy before computing gravity and immediately before the paired hand write.
    bool filter_hands(Output &out, double now) const {
        if (!out.hands || hands_valid(now))
            return true;
        if (out.source != "vision")
            return false;
        out.hands.reset();
        return true;
    }
};
struct WriteTrace {
    const char *stage = "device_write";
    bool arm_published = false;
    unsigned hands_published = 0;
    // Only the backend can identify a transient transport miss. Arbitrary failures stay terminal.
    bool transport_timeout = false;
    bool expired_before_send = false;
    bool late_completion = false;
};
class Device {
  public:
    virtual ~Device() = default;
    virtual std::optional<Reading> poll() = 0;
    // Blocking vendor RPCs run off the writer thread. Only activate() may arm the writer.
    virtual bool prepare(const std::function<bool()> &authorized) = 0;
    virtual bool activate() = 0;
    virtual bool write(Output &out, WriteTrace &trace) = 0;
    virtual bool simulation() const = 0;
};
std::unique_ptr<Device> dds_device(const std::string &interface);
} // namespace g1
