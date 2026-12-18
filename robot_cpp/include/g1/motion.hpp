#pragma once
#include <memory>
#include <string>
#include <nlohmann/json.hpp>

namespace g1 {

// G1_29 and BrainCo Revo2 kinematics. No network, DDS or motor ownership.
// A single tracking worker calls solve/reset. gravity uses only immutable data.
class Motion {
  public:
    explicit Motion(const std::string &assets);
    ~Motion();
    Motion(const Motion &) = delete;
    Motion &operator=(const Motion &) = delete;
    void reset();
    // Validate geometry before an incoming event can refresh tracking or authorize activation.
    // This uses the solver's input checks without solving IK or advancing its filters.
    static bool valid_event(const nlohmann::json &event);
    // head/hands are CAMERA_MOVE and HAND_MOVE events returned by parse_vuer.
    // q,dq are measured left 7 then right 7, in rad and rad/s respectively.
    // Returns q, effort [N m], hand_left and hand_right [0..1]; no blending.
    nlohmann::json solve(const nlohmann::json &head, const nlohmann::json &hands, const nlohmann::json &q,
                         const nlohmann::json &dq);
    nlohmann::json gravity(const nlohmann::json &q) const;

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace g1
