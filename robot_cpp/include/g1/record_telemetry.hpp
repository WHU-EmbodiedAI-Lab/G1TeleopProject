#pragma once
#include "g1/device.hpp"
#include <cmath>

namespace g1 {
// Called on the recorder thread after copying a Reading. Keep TapePoint fields
// at the top level, and retain the additional SDK channels for offline analysis.
// DDS Unix times are distinct from PC2 monotonic times used for alignment.
inline Json record_telemetry(const Reading &r, const Json &touch, double now,
                             const std::optional<Output> &command = std::nullopt) {
    Json out = Json::object();
    // Match the same live, acknowledged command as actions.*.qpos.
    // tauEst below is feedback, not the arm feedforward term.
    if (command) {
        out["commandGravityScale"] = command->gravity_scale;
        out["commandArmEffort"] = command->effort;
    }
    if (fresh(now, r.body.stamp, .1)) {
        out["feedbackAgeMs"] = (now - r.body.stamp) * 1000.;
        out["bodyMonotonic"] = r.body.stamp;
        if (r.body.joints)
            out["joints"] = *r.body.joints;
        if (r.body.rpy)
            out["rpy"] = *r.body.rpy;
        if (r.body.battery)
            out["battery"] = *r.body.battery;
        if (r.joint_data) {
            const auto &j = *r.joint_data;
            out["bodySourceUnixNs"] = j.source_ns;
            out["tick"] = j.tick;
            out["version"] = j.version;
            out["modePr"] = j.mode_pr;
            out["modeMachine"] = j.mode_machine;
            out["quaternion"] = j.quaternion;
            out["gyroscope"] = j.gyroscope;
            out["accelerometer"] = j.accelerometer;
            out["imuTemperature"] = j.imu_temperature;
            out["dq"] = j.dq;
            out["ddq"] = j.ddq;
            out["tauEst"] = j.tau_est;
            out["voltage"] = j.voltage;
            out["temperature"] = j.temperature;
            out["jointMode"] = j.mode;
            out["motorState"] = j.status;
            out["jointSensor"] = j.sensor;
            out["jointReserve"] = j.reserve;
        }
    }

    double oldest = -1;
    for (size_t side = 0; side < r.fingers.size(); ++side) {
        const double stamp = r.hand_stamp[side];
        if (!fresh(now, stamp, .25))
            continue;
        oldest = std::max(oldest, (now - stamp) * 1000.);
        out[side ? "handRight" : "handLeft"] = r.fingers[side];
        out[side ? "handRightMonotonic" : "handLeftMonotonic"] = stamp;
        if (!r.finger_data[side])
            continue;
        const auto &h = *r.finger_data[side];
        // A null element in [Double] would prevent decoding a whole tape.
        // Keep partial readings only in the diagnostic object in that case.
        if (std::all_of(h.dq.begin(), h.dq.end(), [](float x) { return std::isfinite(x); }))
            out[side ? "handRightDQ" : "handLeftDQ"] = h.dq;
        auto &raw = out[side ? "handRightRaw" : "handLeftRaw"];
        raw["sourceUnixNs"] = h.source_ns;
        raw["dq"] = h.dq;
        raw["ddq"] = h.ddq;
        raw["tauEst"] = h.tau_est;
        raw["qRaw"] = h.q_raw;
        raw["dqRaw"] = h.dq_raw;
        raw["ddqRaw"] = h.ddq_raw;
        raw["mode"] = h.mode;
        raw["temperature"] = h.temperature;
        raw["lost"] = h.lost;
        raw["reserve"] = h.reserve;
    }
    if (oldest >= 0)
        out["handAgeMs"] = oldest;

    // Faulted tactile packets stay separate from accepted readings. Preserve
    // per-finger nulls, diagnostic flags, nanosecond stamps and raw counts.
    constexpr std::pair<const char *, const char *> names[] = {
        {"touch_left", "touchLeft"},                 {"touch_right", "touchRight"},
        {"touch_raw_left", "touchRawLeft"},          {"touch_raw_right", "touchRawRight"},
        {"touch_status_left", "touchStatusLeft"},    {"touch_status_right", "touchStatusRight"},
        {"touch_timeout_left", "touchTimeoutLeft"},  {"touch_timeout_right", "touchTimeoutRight"},
        {"touch_left_ns", "touchLeftNs"},            {"touch_right_ns", "touchRightNs"},
        {"touch_left_age_ms", "touchLeftAgeMs"},     {"touch_right_age_ms", "touchRightAgeMs"},
        {"touch_source", "touchSource"},             {"touch_unit", "touchUnit"},
        {"touch_age_ms", "touchAgeMs"},              {"touch_packet_left", "touchPacketLeft"},
        {"touch_packet_right", "touchPacketRight"}};
    for (auto [source, field] : names)
        if (auto it = touch.find(source); it != touch.end() && !it->is_null())
            out[field] = *it;
    return out;
}
} // namespace g1
