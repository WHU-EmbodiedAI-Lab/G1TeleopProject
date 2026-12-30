#include "g1/record_telemetry.hpp"
#include <cassert>
#include <limits>
#include <type_traits>

using namespace g1;
int main() {
    static_assert(std::is_trivially_copyable_v<Reading>);
    Reading r;
    assert(record_telemetry(r, Json{}, 1).empty());
    r.body.stamp = 1;
    r.body.joints.emplace();
    r.body.rpy = {1, 2, 3};
    r.body.battery = 53;
    auto &body = r.joint_data.emplace();
    body.source_ns = 1789100023456789012LL;
    body.tick = 4294967295u;
    body.imu_temperature = -4;
    body.gyroscope = {4, 5, 6};
    for (size_t i = 0; i < body.dq.size(); ++i) {
        r.body.joints->at(i) = double(i);
        body.dq[i] = -float(i);
        body.temperature[i] = {-1, std::int16_t(i + 5)};
        body.tau_est[i] = float(i * 2);
    }
    r.hand_stamp = {.875, 1};
    for (size_t side = 0; side < 2; ++side) {
        auto &hand = r.finger_data[side].emplace();
        hand.source_ns = body.source_ns - 1000;
        hand.lost.fill(4294967295u);
        hand.temperature.fill(201);
        hand.mode.fill(9);
        hand.dq.fill(side ? -2.f : 0.f);
        hand.q_raw.fill(side ? 32.f : 16.f);
        r.fingers[side].fill(side ? .25 : 0);
    }
    Json touch{{"touch_left", {0, nullptr, nullptr, nullptr, 1}},
               {"touch_left_ns", 9007199254740993LL},
               {"touch_raw_left", {{0, 1, 2}, nullptr, nullptr, nullptr, {3, 4, 5}}},
               {"touch_status_left", {0, 4, 6, nullptr, 0}},
               {"touch_timeout_left", {nullptr, {5, 6, 7}, nullptr, nullptr, nullptr}},
               {"touch_packet_left", {{"hardware_type", 6}}},
               {"touch_right", nullptr}};
    auto sample = [&r, &touch](double now) {
        return Json::parse(record_telemetry(r, touch, now).dump());
    };
    const auto full = sample(1.0625);
    assert(!full.contains("commandGravityScale") && !full.contains("commandArmEffort"));
    Output hold;
    hold.source = "hold";
    hold.gravity_scale = .5;
    hold.effort[0] = -3.25;
    hold.effort[7] = -2.1;
    const auto supported = record_telemetry(r, touch, 1.0625, hold);
    assert(supported.at("commandGravityScale") == .5 && supported.at("commandArmEffort") == hold.effort);
    assert(supported.at("tauEst") == full.at("tauEst"));
    assert(full.at("joints").size() == 29 && full.at("joints")[28] == 28);
    assert(full.at("tauEst")[28] == 56 && full.at("temperature")[28][1] == 33);
    assert(full.at("dq")[28] == -28 && full.at("ddq").size() == 29);
    assert(full.at("tick") == 4294967295u && full.at("bodySourceUnixNs") == body.source_ns);
    assert(full.at("imuTemperature") == -4 && full.at("gyroscope")[2] == 6);
    assert(full.at("handAgeMs") == 187.5 && full.at("feedbackAgeMs") == 62.5);
    assert(full.at("handLeft")[0] == 0 && full.at("handRight")[5] == .25);
    assert(full.at("handLeftDQ")[5] == 0 && full.at("handRightDQ")[5] == -2);
    assert(full.at("handLeftRaw")["temperature"][5] == 201);
    assert(full.at("handRightRaw")["lost"][0] == 4294967295u);
    assert(full.at("handRightRaw")["qRaw"][1] == 32);
    assert(full.at("touchLeftNs") == 9007199254740993LL);
    assert(full.at("touchLeft") == touch.at("touch_left") && !full.contains("touchRight"));
    assert(full.at("touchRawLeft") == touch.at("touch_raw_left"));
    assert(full.at("touchStatusLeft") == touch.at("touch_status_left"));
    assert(full.at("touchTimeoutLeft") == touch.at("touch_timeout_left"));
    assert(full.at("touchPacketLeft") == touch.at("touch_packet_left"));
    r.finger_data[1]->dq[3] = std::numeric_limits<float>::quiet_NaN();
    const auto partial = sample(1.125);
    assert(!partial.contains("joints") && !partial.contains("handLeft") && !partial.contains("handLeftRaw"));
    assert(partial.at("handRight")[5] == .25 && !partial.contains("handRightDQ"));
    assert(partial.at("handRightRaw")["dq"][3].is_null());
    assert(!sample(1.25).contains("handAgeMs"));
    assert(!sample(.875).contains("handRight"));
}
