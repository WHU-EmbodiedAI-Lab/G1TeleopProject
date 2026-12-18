#pragma once

#include <array>
#include <string>
#include <nlohmann/json.hpp>

namespace g1 {

// Stage C single-view adapter. It has no access to a controller, actuator or socket.
// The server supplies the original acquisition time and retains the observation.
class N17 {
  public:
    explicit N17(std::string stats_path);
    nlohmann::json observe(const nlohmann::json &state, const std::string &image_id,
                           double acquired_monotonic) const;
    nlohmann::json assess(const nlohmann::json &observation, const nlohmann::json &prediction,
                          double now_monotonic) const;
    using Chunk = std::array<std::array<float, 26>, 16>;
    // Pure numeric conversion for regression checks. Padding is validated and discarded.
    Chunk decode(const nlohmann::json &actions, const std::string &format) const;

  private:
    std::array<std::string, 26> names_;
    struct Bounds {
        std::array<double, 26> low, high;
    };
    Bounds state_, action_;
};
} // namespace g1
