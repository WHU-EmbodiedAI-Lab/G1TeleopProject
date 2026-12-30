#pragma once
#include <string>

namespace g1 {
struct DeepSeekAction {
    enum class Kind { move, stop, rejected, failed };
    Kind kind = Kind::failed;
    double distance_m = 0, lateral_m = 0, yaw_deg = 0;
};

// These may access the credential file. Plan on a worker, never under the writer lock.
// No ownership, speed, duration or arbitrary RPC can be supplied by the model.
bool deepseek_available() noexcept;
DeepSeekAction deepseek_plan(const std::string &instruction, double max_travel_m) noexcept;

namespace deepseek_detail {
// Offline tests use a fake completion. The transport only receives the JSON request.
using Completion = std::string (*)(const std::string &);
DeepSeekAction plan(const std::string &instruction, double max_travel_m, Completion complete) noexcept;
} // namespace deepseek_detail
} // namespace g1
