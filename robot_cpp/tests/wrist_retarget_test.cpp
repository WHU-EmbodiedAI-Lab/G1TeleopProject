#include "g1/motion.hpp"
#include <array>
#include <cmath>
#include <fstream>
#include <iostream>
#include <stdexcept>

using Json = nlohmann::json;

namespace {
void check(bool ok, const char *message) {
    if (!ok)
        throw std::runtime_error(message);
}
} // namespace

int main(int argc, char **argv) try {
    if (argc != 3) {
        std::cerr << "Usage: wrist_retarget_test <assets> <Swift fixture.json>\n";
        return 2;
    }
    const auto fixture = Json::parse(std::ifstream(argv[2]));
    const auto &head = fixture.at("camera");
    check(g1::Motion::valid_event(head), "Invalid camera pose");
    g1::Motion motion(argv[1]);
    const Json rest = std::array<double, 14>{};
    const auto solve = [&](const Json &hands) {
        check(g1::Motion::valid_event(hands), "Invalid hand pose");
        motion.reset(); // Compare the same initial posture without history from the previous gesture.
        return motion.solve(head, hands, rest, rest);
    };
    const auto reject = [&](const Json &hands) {
        check(!g1::Motion::valid_event(hands), "Uncalibrated wrist accepted for tracking");
        try {
            motion.solve(head, hands, rest, rest);
        } catch (const std::invalid_argument &) {
            return;
        }
        throw std::runtime_error("Uncalibrated wrist reached IK");
    };

    const auto &raw = fixture.at("raw");
    const auto &aligned = fixture.at("corrected");
    reject(raw);
    for (const auto *side : {"left", "right"}) {
        auto mixed = aligned;
        mixed["value"][side] = raw.at("value").at(side);
        reject(mixed); // A single bad wrist invalidates the pair.
    }
    const auto open = solve(aligned);
    const auto closed = solve(fixture.at("closed"));
    auto asymmetric = aligned;
    asymmetric["value"]["left"] = fixture.at("closed").at("value").at("left");
    const auto left_fist = solve(asymmetric);

    // The fixture is mirrored about the sagittal plane. Pitch and elbow keep
    // their sign. Shoulder roll/yaw and wrist roll/yaw reverse sign.
    const auto arm = open.at("q").get<std::array<double, 14>>();
    constexpr int mirror[] = {1, -1, -1, 1, -1, 1, -1};
    for (size_t j = 0; j < 7; ++j)
        check(std::abs(arm[j] - mirror[j] * arm[j + 7]) < .02, "Asymmetric arm posture");
    for (size_t j = 0; j < arm.size(); ++j)
        check(std::abs(arm[j] - closed.at("q").at(j).get<double>()) < .01, "Curling fingers moved the arm");

    // Palms down, facing forward. Both wrist pitch and yaw should stay near
    // neutral and the rolls should turn in opposite directions.
    for (int side = 0; side < 2; ++side) {
        const int wrist = side * 7 + 4;
        check((side == 0 ? 1 : -1) * arm[wrist] > .3, "Wrong wrist roll direction");
        check(std::abs(arm[wrist + 1]) < .3 && std::abs(arm[wrist + 2]) < .3, "Wrist pitch/yaw rotated");
        const auto *key = side == 0 ? "hand_left" : "hand_right";
        const auto &expected = side == 0 ? closed : open;
        // Indices 0 and 1 are thumb opposition and flexion, not the four fingers.
        for (int j = 2; j < 6; ++j) {
            check(open.at(key).at(j).get<double>() < .15, "Open palm closed a finger");
            check(closed.at(key).at(j).get<double>() > .5, "Fist failed to close a finger");
            check(std::abs(left_fist.at(key).at(j).get<double>() - expected.at(key).at(j).get<double>()) < .01,
                  "Finger control crossed between hands");
        }
    }
    std::cout << "Swift wrist frames and G1 arm/finger retargeting passed\n";
} catch (const std::exception &error) {
    std::cerr << "Wrist retargeting: " << error.what() << '\n';
    return 1;
}
