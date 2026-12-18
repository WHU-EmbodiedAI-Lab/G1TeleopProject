#pragma once
#include <nlohmann/json.hpp>
#include <vector>

namespace tracking_fixture {
using J = nlohmann::json;
inline J hand(double side) {
    std::vector<double> result(400);
    for (const int idx : {0, 5, 10, 15})
        result[idx] = 1;
    for (int i = 0; i < 25; ++i) {
        const double radius = i ? (i % 5 + 1) * .025 : 0;
        result[16 * i + 12] = side * (.22 + radius * (i / 5 - 2) * .16);
        result[16 * i + 13] = 1.25 + radius * .15;
        result[16 * i + 14] = -.35 - radius;
    }
    return result;
}
inline J camera() {
    return {{"ts", 1},
            {"etype", "CAMERA_MOVE"},
            {"key", "defaultCamera"},
            {"value", {{"camera", {{"matrix", {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 1.5, 0, 1}}}}}}};
}
inline J hands() {
    return {
        {"ts", 2},
        {"etype", "HAND_MOVE"},
        {"key", "hands"},
        {"value",
         {{"left", hand(-1)}, {"right", hand(1)}, {"leftState", J::object()}, {"rightState", J::object()}}}};
}
inline J collapsed() {
    auto msg = hands();
    auto &left = msg["value"]["left"];
    for (int i = 1; i < 25; ++i)
        for (int j = 0; j < 16; ++j)
            left[16 * i + j] = left[j];
    return msg;
}
} // namespace tracking_fixture
