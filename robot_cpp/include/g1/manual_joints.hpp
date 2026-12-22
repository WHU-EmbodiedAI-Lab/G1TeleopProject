#pragma once
#include <array>
#include <limits>

namespace g1 {
struct ManualJoint {
    const char *key, *label, *group;
    double min_deg, max_deg, speed_deg_s;
};

namespace manual_detail {
inline constexpr double degrees_per_rad = 180. / 3.14159265358979323846;

// Keep the serialized float target inside the URDF limits at either slider endpoint.
constexpr ManualJoint body(const char *key, const char *label, const char *group, double lo, double hi,
                           double speed) {
    constexpr double inset_rad = 1e-6;
    return {key, label, group, (lo + inset_rad) * degrees_per_rad, (hi - inset_rad) * degrees_per_rad, speed};
}

// The BrainCo bridge reports normalized motor travel (position / 1000). Use the
// same nominal spans as N17::observe for equivalent angles. A coupled distal
// phalanx has no independent motor or measured angle.
constexpr ManualJoint finger(const char *key, const char *label, const char *group, double span_rad) {
    return {key, label, group, 0., span_rad * degrees_per_rad, 30.};
}
} // namespace manual_detail

// IDs 0..28 follow rt/lowstate.motor_state in PR mode and the limits in
// assets/g1/g1_body29_hand14.urdf. IDs 29..40 follow the two BrainCo DDS
// state/cmd arrays. The optional three-finger hands in the G1 URDF are unused.
inline constexpr std::array<ManualJoint, 41> manual_joints{{
    manual_detail::body("left_hip_pitch_joint", "左髋俯仰", "left_leg", -2.5307, 2.8798, 8),
    manual_detail::body("left_hip_roll_joint", "左髋横滚", "left_leg", -0.5236, 2.9671, 8),
    manual_detail::body("left_hip_yaw_joint", "左髋偏航", "left_leg", -2.7576, 2.7576, 8),
    manual_detail::body("left_knee_joint", "左膝屈伸", "left_leg", -0.087267, 2.8798, 8),
    manual_detail::body("left_ankle_pitch_joint", "左踝俯仰", "left_leg", -0.87267, 0.5236, 8),
    manual_detail::body("left_ankle_roll_joint", "左踝横滚", "left_leg", -0.2618, 0.2618, 8),
    manual_detail::body("right_hip_pitch_joint", "右髋俯仰", "right_leg", -2.5307, 2.8798, 8),
    manual_detail::body("right_hip_roll_joint", "右髋横滚", "right_leg", -2.9671, 0.5236, 8),
    manual_detail::body("right_hip_yaw_joint", "右髋偏航", "right_leg", -2.7576, 2.7576, 8),
    manual_detail::body("right_knee_joint", "右膝屈伸", "right_leg", -0.087267, 2.8798, 8),
    manual_detail::body("right_ankle_pitch_joint", "右踝俯仰", "right_leg", -0.87267, 0.5236, 8),
    manual_detail::body("right_ankle_roll_joint", "右踝横滚", "right_leg", -0.2618, 0.2618, 8),
    manual_detail::body("waist_yaw_joint", "腰部偏航", "waist", -2.618, 2.618, 8),
    manual_detail::body("waist_roll_joint", "腰部横滚", "waist", -0.52, 0.52, 8),
    manual_detail::body("waist_pitch_joint", "腰部俯仰", "waist", -0.52, 0.52, 8),
    manual_detail::body("left_shoulder_pitch_joint", "左肩俯仰", "left_arm", -3.0892, 2.6704, 15),
    manual_detail::body("left_shoulder_roll_joint", "左肩横滚", "left_arm", -1.5882, 2.2515, 15),
    manual_detail::body("left_shoulder_yaw_joint", "左肩偏航", "left_arm", -2.618, 2.618, 15),
    manual_detail::body("left_elbow_joint", "左肘屈伸", "left_arm", -1.0472, 2.0944, 15),
    manual_detail::body("left_wrist_roll_joint", "左腕横滚", "left_arm", -1.972222054, 1.972222054, 15),
    manual_detail::body("left_wrist_pitch_joint", "左腕俯仰", "left_arm", -1.614429558, 1.614429558, 15),
    manual_detail::body("left_wrist_yaw_joint", "左腕偏航", "left_arm", -1.614429558, 1.614429558, 15),
    manual_detail::body("right_shoulder_pitch_joint", "右肩俯仰", "right_arm", -3.0892, 2.6704, 15),
    manual_detail::body("right_shoulder_roll_joint", "右肩横滚", "right_arm", -2.2515, 1.5882, 15),
    manual_detail::body("right_shoulder_yaw_joint", "右肩偏航", "right_arm", -2.618, 2.618, 15),
    manual_detail::body("right_elbow_joint", "右肘屈伸", "right_arm", -1.0472, 2.0944, 15),
    manual_detail::body("right_wrist_roll_joint", "右腕横滚", "right_arm", -1.972222054, 1.972222054, 15),
    manual_detail::body("right_wrist_pitch_joint", "右腕俯仰", "right_arm", -1.614429558, 1.614429558, 15),
    manual_detail::body("right_wrist_yaw_joint", "右腕偏航", "right_arm", -1.614429558, 1.614429558, 15),
    manual_detail::finger("left_thumb_metacarpal_joint", "左拇指掌骨", "left_hand", 1.52),
    manual_detail::finger("left_thumb_proximal_joint", "左拇指近节", "left_hand", 1.05),
    manual_detail::finger("left_index_proximal_joint", "左食指", "left_hand", 1.47),
    manual_detail::finger("left_middle_proximal_joint", "左中指", "left_hand", 1.47),
    manual_detail::finger("left_ring_proximal_joint", "左无名指", "left_hand", 1.47),
    manual_detail::finger("left_pinky_proximal_joint", "左小指", "left_hand", 1.47),
    manual_detail::finger("right_thumb_metacarpal_joint", "右拇指掌骨", "right_hand", 1.52),
    manual_detail::finger("right_thumb_proximal_joint", "右拇指近节", "right_hand", 1.05),
    manual_detail::finger("right_index_proximal_joint", "右食指", "right_hand", 1.47),
    manual_detail::finger("right_middle_proximal_joint", "右中指", "right_hand", 1.47),
    manual_detail::finger("right_ring_proximal_joint", "右无名指", "right_hand", 1.47),
    manual_detail::finger("right_pinky_proximal_joint", "右小指", "right_hand", 1.47),
}};

// Convert without clipping. Callers validate targets and can see feedback beyond a soft limit.
inline constexpr double manual_to_deg(int id, double native) {
    if (id < 0 || id >= static_cast<int>(manual_joints.size()))
        return std::numeric_limits<double>::quiet_NaN();
    return native * (id < 29 ? manual_detail::degrees_per_rad : manual_joints[id].max_deg);
}
inline constexpr double manual_from_deg(int id, double degrees) {
    if (id < 0 || id >= static_cast<int>(manual_joints.size()))
        return std::numeric_limits<double>::quiet_NaN();
    return degrees / (id < 29 ? manual_detail::degrees_per_rad : manual_joints[id].max_deg);
}
} // namespace g1
