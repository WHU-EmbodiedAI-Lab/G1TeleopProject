#include "g1/n17.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <limits>
#include <stdexcept>

namespace g1 {
namespace {
using Json = nlohmann::json;
constexpr char kSchema[] = "g1.brainco.stage_c.v1";
constexpr std::array<double, 6> kHandScale{1.52, 1.05, 1.47, 1.47, 1.47, 1.47};
constexpr std::array<const char *, 7> kArm{"shoulder_pitch", "shoulder_roll", "shoulder_yaw", "elbow",
                                           "wrist_roll",     "wrist_pitch",   "wrist_yaw"};
constexpr std::array<const char *, 6> kHand{"thumb_metacarpal", "thumb_proximal", "index_proximal",
                                            "middle_proximal",  "ring_proximal",  "pinky_proximal"};

void require(bool ok, const char *reason) {
    if (!ok)
        throw std::invalid_argument(reason);
}
const Json &field(const Json &obj, const char *key) {
    auto it = obj.find(key);
    require(it != obj.end(), "n17_missing_field");
    return *it;
}
const Json &array(const Json &a, std::size_t size) {
    require(a.is_array() && a.size() == size, "n17_bad_shape");
    return a;
}
double number(const Json &v) {
    require(v.is_number(), "n17_bad_number");
    double x = v.get<double>();
    require(std::isfinite(x) && std::abs(x) <= std::numeric_limits<float>::max(), "n17_bad_number");
    return x;
}
void check_source(const Json &obj) {
    for (auto key : {"runtime_id", "epoch", "sample"}) {
        const auto &x = field(obj, key);
        require(x.is_number_integer() && x > 0 && x <= 9007199254740991LL, "n17_bad_source");
    }
}
bool valid_image_id(const std::string &s) {
    return s.size() == 64 && s.find_first_not_of("0123456789abcdef") == std::string::npos;
}
} // namespace

N17::N17(std::string stats_path) {
    std::ifstream file(stats_path);
    require(file.good(), "n17_stats_unavailable");
    auto stats = Json::parse(file, nullptr, false);
    require(stats.is_object() && field(stats, "slot") == "new_embodiment" &&
                field(stats, "action_rep") == Json::array({"ABSOLUTE", "ABSOLUTE"}) &&
                field(stats, "valid_horizon") == 16 && field(stats, "padded_horizon") == 40 &&
                field(stats, "control_hz") == 20 && field(stats, "clip_outliers") == true,
            "n17_wrong_profile");
    for (int side = 0; side < 2; ++side) {
        const std::string prefix = side == 0 ? "left_" : "right_";
        for (std::size_t j = 0; j < kArm.size(); ++j)
            names_[2 * j + side] = prefix + kArm[j] + "_joint";
        for (std::size_t j = 0; j < kHand.size(); ++j)
            names_[14 + 6 * side + j] = prefix + kHand[j] + "_joint";
    }
    require(field(stats, "joint_names") == Json(names_), "n17_joint_order_mismatch");
    auto load = [&](const Json &obj, Bounds &bounds) {
        const auto &lo = array(field(obj, "q01"), 26);
        const auto &hi = array(field(obj, "q99"), 26);
        for (int j = 0; j < 26; ++j) {
            bounds.low[j] = number(lo[j]);
            bounds.high[j] = number(hi[j]);
            require(bounds.low[j] <= bounds.high[j], "n17_bad_percentile");
        }
    };
    load(field(stats, "state"), state_);
    load(field(stats, "action"), action_);
}

bool N17::learned_finger(std::size_t index) const {
    return index < 12 && action_.high[14 + index] > action_.low[14 + index];
}

Json N17::observe(const Json &state, const std::string &image_id, double acquired_monotonic) const {
    check_source(state);
    require(valid_image_id(image_id), "n17_bad_image_digest");
    require(std::isfinite(acquired_monotonic) && acquired_monotonic >= 0, "n17_bad_time");
    const auto &arms = array(field(state, "q"), 14);
    const auto calibrated = state.contains("calibrated_hand_ranges");
    if (calibrated)
        array(state.at("calibrated_hand_ranges"), 12);
    std::array<float, 26> q{}, x{};
    for (int side = 0; side < 2; ++side) {
        for (int j = 0; j < 7; ++j)
            q[2 * j + side] = static_cast<float>(number(arms[7 * side + j]));
        const auto &hand = array(field(state, side ? "hand_right" : "hand_left"), 6);
        for (int j = 0; j < 6; ++j) {
            double v = number(hand[j]);
            require(v >= 0 && v <= 1, "n17_bad_hand_position");
            const auto index = 6 * side + j;
            double radians = v * kHandScale[j];
            if (calibrated) {
                // Invert the same per-motor map as Runtime::predict, including
                // the thumb's second axis and any reversed calibration.
                const auto &range = array(state.at("calibrated_hand_ranges").at(index), 2);
                const auto lo = number(range.at(0)), hi = number(range.at(1));
                require(std::abs(hi - lo) >= .001, "invalid_calibration");
                radians = lo + v * (hi - lo);
            }
            q[14 + index] = static_cast<float>(radians);
        }
    }
    Json outliers = Json::array(), constants = Json::array();
    for (int j = 0; j < 26; ++j) {
        double lo = state_.low[j], hi = state_.high[j];
        if (q[j] < lo || q[j] > hi)
            outliers.push_back(names_[j]);
        // native_io.normalize uses float32 assignment before centering a second time.
        if (hi - lo > 1e-8 + 1e-5 * std::abs(lo)) {
            float unit = static_cast<float>((q[j] - lo) / (hi - lo));
            x[j] = std::clamp(2.f * unit - 1.f, -1.f, 1.f);
        }
        if (action_.high[j] == action_.low[j])
            constants.push_back(names_[j]);
    }
    return {{"schema", kSchema},
            {"shadow_only", true},
            {"runtime_id", state.at("runtime_id")},
            {"epoch", state.at("epoch")},
            {"sample", state.at("sample")},
            {"image_id", image_id},
            {"acquired_monotonic", acquired_monotonic},
            {"joint_names", names_},
            {"state_rad", q},
            {"normalized_state", x},
            {"hand_angles_calibrated", calibrated},
            {"outside_q01_q99", outliers},
            {"zero_range_action", constants},
            {"valid_steps", 16},
            {"padded_steps", 40},
            {"step_ms", 50},
            {"horizon_ms", 800}};
}

N17::Chunk N17::decode(const Json &actions, const std::string &format) const {
    const bool normalized = format == "normalized";
    require(normalized || format == "absolute_rad", "n17_bad_format");
    array(actions, normalized ? 40 : 16);
    Chunk output{};
    for (std::size_t i = 0; i < actions.size(); ++i) {
        const auto &row = array(actions[i], 26);
        for (int j = 0; j < 26; ++j) {
            float v = static_cast<float>(number(row[j]));
            if (i >= output.size())
                continue;
            if (normalized) {
                float scaled = (std::clamp(v, -1.f, 1.f) + 1.f) / 2.f;
                v = static_cast<float>(action_.low[j] + scaled * (action_.high[j] - action_.low[j]));
            }
            output[i][j] = v;
        }
    }
    return output;
}

Json N17::assess(const Json &obs, const Json &pred, double now_monotonic) const {
    check_source(obs);
    check_source(pred);
    require(pred.size() == 7, "n17_unexpected_field");
    require(field(obs, "schema") == kSchema &&
                (field(obs, "shadow_only") == true ||
                 (field(obs, "shadow_only") == false && field(obs, "target_supported") == true)) &&
                field(obs, "image_id").is_string() && valid_image_id(obs.at("image_id").get<std::string>()),
            "n17_bad_observation");
    for (auto key : {"schema", "runtime_id", "epoch", "sample", "image_id"})
        require(field(pred, key) == field(obs, key), "n17_source_mismatch");
    const double stamp = number(field(obs, "acquired_monotonic"));
    require(stamp >= 0 && std::isfinite(now_monotonic) && now_monotonic >= stamp &&
                std::isfinite(now_monotonic * 1000.),
            "n17_bad_time");
    require(field(pred, "format").is_string(), "n17_bad_format");
    const auto actions = decode(field(pred, "actions"), pred.at("format").get<std::string>());
    const auto &measured = array(field(obs, "state_rad"), 26);
    std::array<double, 26> q{};
    for (int j = 0; j < 26; ++j)
        q[j] = number(measured[j]);
    double first = 0, peak = 0, jump = 0, hand_peak = 0;
    int first_index = 0, outside = 0;
    Json by_side = Json::object();
    for (int side = 0; side < 2; ++side) {
        double side_max = 0;
        int index = side;
        for (int j = side; j < 14; j += 2) {
            const double error = std::abs(actions[0][j] - q[j]);
            if (error > side_max) {
                side_max = error;
                index = j;
            }
        }
        if (side_max > first) {
            first = side_max;
            first_index = index;
        }
        by_side[side ? "right" : "left"] = {
            {"joint", names_[index]},
            {"delta_rad", actions[0][index] - q[index]},
            {"delta_deg", (actions[0][index] - q[index]) * 180. / std::acos(-1.)}};
    }
    for (std::size_t i = 0; i < actions.size(); ++i) {
        for (int j = 0; j < 26; ++j) {
            double a = actions[i][j], delta = std::abs(a - q[j]);
            if (j < 14) {
                peak = std::max(peak, delta);
                if (i > 0)
                    jump = std::max(jump, std::abs(a - actions[i - 1][j]));
            } else
                hand_peak = std::max(hand_peak, delta);
            if (a < static_cast<float>(action_.low[j]) || a > static_cast<float>(action_.high[j]))
                ++outside;
        }
    }
    // All deadlines use the original observation, never the return time of inference.
    return {{"schema", kSchema},
            {"runtime_id", obs.at("runtime_id")},
            {"epoch", obs.at("epoch")},
            {"sample", obs.at("sample")},
            {"image_id", obs.at("image_id")},
            {"shadow_only", true},
            {"executed", false},
            {"age_ms", (now_monotonic - stamp) * 1000.},
            // Matches the relaxed N1.7 windows in control.hpp.
            {"stale_sample", now_monotonic >= stamp + 2.5},
            {"target_expired", now_monotonic >= stamp + 3.0},
            {"horizon_elapsed", now_monotonic >= stamp + 0.800},
            {"valid_steps", 16},
            {"step_ms", 50},
            {"horizon_ms", 800},
            {"first_arm_delta_max_rad", first},
            {"first_arm_joint", names_[first_index]},
            {"first_arm_error", by_side},
            {"peak_arm_delta_rad", peak},
            {"peak_arm_step_rad", jump},
            {"peak_hand_delta_rad", hand_peak},
            {"first_arm_offset_exceeded", first > 0.40},
            {"arm_step_rate_exceeded", jump > 0.35 * 0.05},
            {"outside_action_percentiles", outside},
            {"hand_angles_calibrated", obs.value("hand_angles_calibrated", false)}};
}
} // namespace g1
