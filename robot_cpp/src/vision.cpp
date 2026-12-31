#include "g1/vision.hpp"

#include <arpa/inet.h>
#include <algorithm>
#include <charconv>
#include <cmath>
#include <limits>
#include <stdexcept>
#include <string_view>

namespace g1 {
namespace {
using Json = nlohmann::json;
using Reply = std::pair<int, Json>;
constexpr char launcher_version[] = "G1Controller-1.1.1";
constexpr std::uint64_t max_id = (1ULL << 53) - 1;

// Limit the native MessagePack decoder to the Swift event grammar before
// accepting array sizes. Plain from_msgpack also accepts arbitrary nesting.
struct VuerReader final : nlohmann::json_sax<Json> {
    Json root;
    std::vector<Json *> stack;
    std::string pending;
    Json *append(Json value) {
        if (stack.empty()) {
            root = std::move(value);
            return &root;
        }
        auto &parent = *stack.back();
        if (parent.is_object()) {
            auto &item = parent[pending];
            item = std::move(value);
            return &item;
        }
        parent.push_back(std::move(value));
        return &parent.back();
    }
    bool null() override { return false; }
    bool boolean(bool x) override { return append(x); }
    bool number_integer(number_integer_t x) override { return append(x); }
    bool number_unsigned(number_unsigned_t x) override { return append(x); }
    bool number_float(number_float_t x, const string_t &) override {
        return std::isfinite(x) && std::abs(x) <= std::numeric_limits<float>::max() && append(x);
    }
    bool string(string_t &s) override { return s.size() <= 64 && append(s); }
    bool binary(binary_t &) override { return false; }
    bool key(string_t &k) override {
        if (k.size() > 64 || stack.empty() || stack.back()->contains(k))
            return false;
        pending = k;
        return true;
    }
    bool start_object(std::size_t size) override {
        if (size > 16 || stack.size() >= 3 || (!stack.empty() && !stack.back()->is_object()))
            return false;
        stack.push_back(append(Json::object()));
        return true;
    }
    bool start_array(std::size_t size) override {
        if ((size != 16 && size != 88 && size != 400) || stack.empty() || stack.size() > 3 ||
            !stack.back()->is_object())
            return false;
        auto *a = append(Json::array());
        a->get_ref<Json::array_t &>().reserve(size);
        stack.push_back(a);
        return true;
    }
    bool end_array() override {
        stack.pop_back();
        return true;
    }
    bool end_object() override {
        stack.pop_back();
        return true;
    }
    bool parse_error(std::size_t, const std::string &, const Json::exception &) override { return false; }
};

bool array_valid(const Json &array, size_t size) {
    return array.is_array() && array.size() == size &&
           std::all_of(array.begin(), array.end(), [](const Json &value) { return value.is_number(); });
}

// The tracking code expects column-major 4x4 poses. Keep all transmitted numbers
// unchanged, including wrist rotation, and reconstruct the same zero padding as Swift.
Json expand_hand(const Json &compact) {
    Json full(400, 0);
    std::copy_n(compact.begin(), 16, full.begin());
    for (int i = 1; i < 25; ++i)
        std::copy_n(compact.begin() + 16 + (i - 1) * 3, 3, full.begin() + 16 * i + 12);
    return full;
}

const Json &field(const Json &object, const char *key) {
    static const Json missing;
    const auto found = object.find(key);
    return found == object.end() ? missing : *found;
}

bool flag(const Json &object, const char *key, bool fallback = false) {
    const auto &value = field(object, key);
    return value.is_boolean() ? value.get<bool>() : fallback;
}

Json optional(const Json &object, const char *key, const Json &fallback) {
    return object.contains(key) ? object.at(key) : fallback;
}

bool valid_peer(const std::string &peer, const Json &address) {
    in_addr addr{};
    if (peer != address || peer.find('\0') != std::string::npos ||
        inet_pton(AF_INET, peer.c_str(), &addr) != 1)
        return false;
    const auto ip = ntohl(addr.s_addr);
    return ip != 0 && (ip >> 24) != 127 && (ip >> 24) < 224;
}

bool parse_id(std::string_view text, std::uint64_t &value) {
    if (text.empty() || text.size() > 16 || text[0] == '0')
        return false;
    const auto result = std::from_chars(text.data(), text.data() + text.size(), value);
    return result.ec == std::errc() && result.ptr == text.data() + text.size() && value > 0 &&
           value <= max_id;
}

Json power_reading(std::string_view value) {
    const auto comma = value.find(',');
    if (comma != std::string_view::npos && comma <= 3) {
        std::uint64_t battery = 0;
        const auto level = value.substr(0, comma), power = value.substr(comma + 1);
        if ((level == "0" || parse_id(level, battery)) && battery <= 100 &&
            (power == "charging" || power == "unplugged" || power == "full" || power == "unknown"))
            return {{"battery", battery}, {"power", std::string(power)}};
    }
    return {{"battery", nullptr}, {"power", nullptr}};
}

bool current_request(const Json &state, std::uint64_t epoch, std::uint64_t sample) {
    const auto &h = state.at("hb");
    // Only the arbiter has the sample history. Do not replace a stale sample.
    return state.at("hb_age") < 0.7 && h.at("CONTROL_EPOCH").is_number_integer() &&
           h.at("CONTROL_EPOCH") == epoch && h.at("CONTROL_SAMPLE").is_number_integer() &&
           h.at("CONTROL_SAMPLE") >= sample && h.at("CONTROL_SAMPLE") <= max_id;
}

bool restart_allowed(const Json &status, const Json &state, std::uint64_t epoch, std::uint64_t sample) {
    const auto &h = state.at("hb");
    return current_request(state, epoch, sample) &&
           h.at("CONTROL_PHASE") == "vision" && h.at("G1_SUPERVISED") == true &&
           (h.at("MAC_ONLINE") == true || flag(h, "VISION_INDEPENDENT")) && h.at("CAN_RESTART") == true &&
           field(status, "vision_following") == false && field(status, "locked") == false &&
           field(status, "restart_pending") == false && field(status, "returning") == false &&
           h.at("INITIALIZING") == false && h.at("RECORD_RUNNING") == false && h.at("STOP") == false;
}
} // namespace

Json parse_vuer(const std::vector<std::uint8_t> &packet) {
    VuerReader reader;
    if (packet.empty() || packet.size() > 16384 ||
        !Json::sax_parse(packet, &reader, Json::input_format_t::msgpack, true))
        throw std::invalid_argument("invalid Vuer MessagePack");
    auto &root = reader.root;
    auto &value = field(root, "value");
    const auto &time = field(root, "ts");
    if (!time.is_number_integer() || time < 0 || !value.is_object())
        throw std::invalid_argument("invalid Vuer envelope");
    auto &type = field(root, "etype");
    const bool scoped = root.contains("manual_epoch") || root.contains("manual_runtime");
    if (scoped) {
        auto identifier = [](const Json &n) { return n.is_number_integer() && n > 0 && n <= max_id; };
        if (type != "CAMERA_MOVE" || !identifier(field(root, "manual_epoch")) ||
            !identifier(field(root, "manual_runtime")) || !identifier(time) ||
            root.contains("return_epoch") || root.contains("return_runtime"))
            throw std::invalid_argument("invalid manual tracking envelope");
    }
    if (root.contains("return_epoch") || root.contains("return_runtime")) {
        auto identifier = [](const Json &n) { return n.is_number_integer() && n > 0 && n <= max_id; };
        if (type != "CAMERA_MOVE" || !identifier(field(root, "return_epoch")) ||
            !identifier(field(root, "return_runtime")) || !identifier(time))
            throw std::invalid_argument("invalid return tracking envelope");
    }
    if (type == "HAND_MOVE" && field(root, "key") == "hands") {
        const auto &left = field(value, "left");
        const auto &right = field(value, "right");
        if (!field(value, "leftState").is_object() || !field(value, "rightState").is_object())
            throw std::invalid_argument("invalid Vuer hand states");
        if (array_valid(left, 400) && array_valid(right, 400))
            return std::move(root);
        if (array_valid(left, 88) && array_valid(right, 88)) {
            root["value"]["left"] = expand_hand(left);
            root["value"]["right"] = expand_hand(right);
            return std::move(root);
        }
    } else if (type == "CAMERA_MOVE" && field(root, "key") == "defaultCamera" &&
               array_valid(field(field(value, "camera"), "matrix"), 16)) {
        return std::move(root);
    }
    throw std::invalid_argument("invalid Vuer event");
}

CameraRequest camera_request(const std::string &target, const std::string &authorization,
                             const std::string &token, bool loopback) {
    constexpr auto forbidden = 401;
    if (token.size() != 64 || authorization.size() != 71 || authorization.compare(0, 7, "Bearer ") != 0)
        return {forbidden, {}, 0};
    unsigned differences = 0;
    for (size_t i = 0; i < 64; ++i) {
        const unsigned char c = token[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')))
            return {forbidden, {}, 0};
        differences |= c ^ static_cast<unsigned char>(authorization[7 + i]);
    }
    if (differences)
        return {forbidden, {}, 0};
    if (target == "/health")
        return {200, {}, 0};
    const std::string prefix = "/v1/camera/";
    if (target.compare(0, prefix.size(), prefix) != 0)
        return {404, {}, 0};
    const auto split = target.find('?');
    const auto name = target.substr(prefix.size(), split - prefix.size());
    if (name != "front" && name != "left" && name != "right")
        return {404, {}, 0};
    const auto query = split == std::string::npos ? "fps=10" : target.substr(split + 1);
    const bool local_record =
        query == "fps=10&local_record=1" || query == "fps=15&local_record=1" || query == "local_record=1";
    if (local_record && (!loopback || name != "front"))
        return {403, {}, 0};
    if (local_record || query == "fps=10" || query == "fps=15")
        return {200, name, 10, local_record};
    // Only the new, explicit profiles select higher rates. No change to recording clients.
    const auto delimiter = query.find('&');
    const auto rate = query.substr(0, delimiter);
    int fps = rate == "fps=60" ? 60 : rate == "fps=30" ? 30 : rate == "fps=10" ? 10 : 0;
    if (!fps)
        return {400, {}, 0};
    const auto option = delimiter == std::string::npos ? "quality=auto" : query.substr(delimiter + 1);
    if (option == "quality=auto" || option == "quality=smooth")
        return {200, name, fps, false, PreviewQuality::smooth, option == "quality=auto"};
    if (option == "quality=balanced")
        return {200, name, fps, false, PreviewQuality::balanced};
    if (option == "quality=detail")
        return {200, name, fps, false, PreviewQuality::detail};
    return {400, {}, 0};
}

bool CameraAck::take(unsigned limit) {
    std::lock_guard<std::mutex> guard(mutex_);
    if (limit > 2 || outstanding_ >= limit)
        return false;
    ++outstanding_;
    return true;
}
bool CameraAck::receive(const std::string &text) {
    std::lock_guard<std::mutex> guard(mutex_);
    if (text != "ack" || outstanding_ == 0)
        return false;
    --outstanding_;
    return true;
}
unsigned CameraAck::in_flight() const {
    std::lock_guard<std::mutex> guard(mutex_);
    return outstanding_;
}

void VisionPower::record(const Json &value, Clock::time_point now) {
    std::lock_guard<std::mutex> guard(mutex_);
    const Json &level = field(value, "battery");
    const Json &power = field(value, "power");
    stamp_ = now;
    battery_ = -1;
    if (level.is_number_integer() && level >= 0 && level <= 100 &&
        (power == "full" || power == "unplugged" || power == "charging" || power == "unknown")) {
        battery_ = level.get<int>();
        power_ = power.get<std::string>();
    }
}
Json VisionPower::snapshot(Clock::time_point now) const {
    std::lock_guard<std::mutex> guard(mutex_);
    const double age = std::chrono::duration<double, std::milli>(now - stamp_).count();
    if (battery_ < 0 || age < 0 || age >= 3000)
        return {
            {"vision_battery", nullptr}, {"vision_power_state", nullptr}, {"vision_power_age_ms", nullptr}};
    return {{"vision_battery", battery_},
            {"vision_power_state", power_},
            {"vision_power_age_ms", std::round(age * 100.0) / 100.0}};
}

const char *headset_mode(const std::string &verb) {
    if (verb == "CMD_UPPER") return "upper";
    if (verb == "CMD_MOBILE") return "mobile";
    if (verb == "CMD_FULL") return "full";
    if (verb == "CMD_SPORT") return "sport";
    if (verb == "CMD_OFF" || verb == "CMD_CANCEL_MODE") return "off";
    return nullptr;
}

const char *mode_message(const std::string &issue) {
    if (issue == "takeover_required")
        return "请先选择模式并接管控制权，再开始遥操";
    if (issue == "owner_required")
        return "仅当前控制端可以退出模式，请先接管";
    if (issue == "lower_out_of_range")
        return "下肢或腰部关节超出全身控制范围，请先核查姿态";
    if (issue == "recording_busy")
        return "请等待录制、保存和数据处理结束";
    if (issue == "handoff_interrupted")
        return "平滑交接中断，请检查反馈、控制连接和机器人是否停稳";
    if (issue == "handoff_tracking_error")
        return "平滑交接时关节偏差超限，请核查实际姿态和支撑";
    if (issue == "upper_not_ready")
        return "上肢控制未就绪，请核对步态、模式交接和双臂控制权";
    if (issue == "finger_stop_unavailable" || issue == "hand_feedback_expired")
        return "请检查两侧灵巧手反馈与手桥的单指停止能力";
    if (issue == "finger_stop_unconfirmed")
        return "手桥未确认所有故障轴已收到停止指令，请现场核查灵巧手";
    if (issue == "arms_only_takeover")
        return "手指异常，请先在头显接管「仅上肢」或「站立 + 上肢」，再核对能否仅启动双臂";
    if (issue == "confirm_arms_only")
        return "手指已隔离，请确认现场安全后明确选择仅双臂跟随";
    if (issue == "arms_only")
        return "手指隔离期间仅可跟随双臂，不能开启跟随移动";
    if (issue == "tracking_stale")
        return "双手追踪未更新，请将双手保持在头显视野中";
    if (issue == "camera_stale")
        return "请保持头显追踪，等头部数据恢复后再切换";
    if (issue == "stale_epoch" || issue == "stale_sample")
        return "控制状态已变化，请核对最新模式后重新选择";
    if (issue == "hold_unsettled")
        return "双臂持位尚未稳定，请检查关节偏差";
    if (issue == "controller_busy" || issue == "manual_owned" || issue == "switching")
        return "当前控制尚未空闲，请先暂停跟随、移动或其他动作";
    if (issue == "not_stationary")
        return "请等待机身和关节停稳";
    if (issue == "stand_not_level")
        return "站立姿态未通过预检，请核查支撑和双脚着地情况";
    if (issue == "odometry_unavailable")
        return "里程计反馈未就绪，暂不能切换";
    if (issue == "feedback_unavailable" || issue == "gait_not_ready")
        return "等待机载关节和步态反馈恢复";
    if (issue == "mac_stop" || issue == "vision_stop_emergency" || issue == "locked")
        return "软件急停已锁定，请核查急停原因并恢复待命后再切换";
    if (issue == "maintenance_lock" || issue == "manual_unavailable")
        return "PC2 未开放手动控制，请核查维护锁和机载配置";
    if (issue == "transition_lease_lost" || issue == "manual_expired" || issue == "manual_inactive")
        return "新控制会话的心跳中断，切换已取消，请检查追踪和连接";
    if (issue == "transition_feedback_lost" || issue == "feedback_timeout" || issue == "manual_feedback_expired")
        return "切换时机载反馈中断，请核对关节、姿态和步态状态";
    if (issue == "transition_timeout")
        return "等待步态切换超时，请核对机载实际模式和站立姿态";
    if (issue == "transition_cancelled" || issue == "transition_rejected" || issue == "transition_failed")
        return "原厂运动服务未完成切换，请核对实际步态和控制权";
    if (issue == "transition_arm_release_failed" || issue == "low_release_failed" || issue == "low_authority_lost")
        return "原控制器交接失败，请核对机载控制权";
    if (issue == "unsupported_fsm")
        return "当前原厂步态状态不支持直接切换";
    if (issue == "unsafe_posture" || issue == "balance_not_stable")
        return "姿态或平衡未达标，切换已中止，请核查支撑和站姿";
    if (issue == "waist_feedback_invalid" || issue == "waist_tracking_error")
        return "腰部反馈超出允许范围，无法保持移动模式";
    if (issue == "manual_tracking_error")
        return "关节未跟上目标，已中止切换";
    if (issue == "gait_lost" || issue == "gait_worker_failed")
        return "步态反馈中断，请核对原厂运动服务";
    if (issue == "activation_unavailable" || issue == "manual_writer_failed")
        return "机载控制器未就绪，请核对电机和写入状态";
    return nullptr;
}

Json service_restart_fields(const std::string &wire) {
    constexpr std::string_view prefix = "CMD_SERVICE_RESTART.";
    std::string_view v(wire);
    if (v.substr(0, prefix.size()) != prefix)
        return {};
    v.remove_prefix(prefix.size());
    const auto first = v.find('.');
    const auto second = v.find('.', first + 1);
    std::uint64_t runtime, epoch, ms;
    if (first == v.npos || second == v.npos || !parse_id(v.substr(0, first), runtime) ||
        !parse_id(v.substr(first + 1, second - first - 1), epoch) || !parse_id(v.substr(second + 1), ms))
        return {};
    return {{"runtime_id", runtime}, {"epoch", epoch}, {"service_restart_ms", ms}, {"confirmed", true}};
}

Json vision_state(const Json &s, const Json &c) {
    const bool following = flag(s, "vision_following");
    const bool ready = flag(c, "ready", flag(s, "ready"));
    const bool stopping = flag(c, "stopping");
    const bool recording = flag(c, "recording");
    const bool port = flag(c, "teleop_port");
    const bool available = ready && !stopping && !recording && !flag(c, "record_pending");
    const bool runtime = flag(s, "runtime_ready") || flag(s, "can_vision");
    const bool returning = flag(s, "returning");
    const auto &mode = field(s, "mode");
    const auto &weight = field(s, "arm_sdk_weight");
    const bool initializing = flag(c, "initializing", mode == "manual"
        ? flag(s, "mode_switching") || (weight.is_number() &&
          (field(s, "manual_mode") == "sport" ? weight > 0 : weight < 1))
        : (following || flag(c, "activation_claimed")) && !runtime);
    const auto &start_reason = field(s, "vision_start_issue");
    const char *start_issue = start_reason.is_string() ? mode_message(start_reason.get_ref<const std::string &>()) : nullptr;
    const bool saving = flag(c, "home_saving");
    // The arbiter can allow a return from a settled hold as well as from active following.
    const bool home_controls = available && mode == "vision" && !flag(s, "locked", true) &&
                               !returning && !saving;
    Json stop_source;
    if (field(s, "reason") == "mac_stop")
        stop_source = "mac";
    else if (field(s, "reason") == "vision_stop_emergency")
        stop_source = "vision";
    const auto &sample = field(s, "sample");
    const auto &age_field = field(c, "hb_age");
    const double age = age_field.is_number() ? age_field.get<double>() : (c.contains("hb_age") ? 999.0 : 0.0);
    const double elapsed = std::isfinite(age) && age >= 0 ? age : 999.0;
    const bool fresh = elapsed < 2.0;
    // G1_SUPERVISED identifies the epoch/sample protocol, independent of Mac presence.
    const auto &reason = field(s, "reason");
    const auto issue = reason.is_string() ? mode_message(reason.get_ref<const std::string &>()) : nullptr;
    Json h = {{"G1_SUPERVISED", flag(s, "mac_stop_only") || flag(s, "supervision_required", true)},
              {"MAC_STOP_ONLY", flag(s, "mac_stop_only")},
              {"AUTO_API", flag(s, "mac_stop_only")},
              {"CAN_ESTOP", true},
              {"MAC_ESTOP", !stop_source.is_null()}, // Older headsets use this to show Resume.
              {"ESTOP_SOURCE", stop_source},
              {"VISION_INDEPENDENT", flag(s, "vision_independent")},
              {"MAC_ONLINE", flag(s, "mac_online")},
              {"G1_BATTERY", field(s, "battery")},
              {"MAINTENANCE_LOCK", field(s, "reason") == "maintenance_lock"},
              {"FATAL", flag(s, "fatal")},
              {"LOCKED", flag(s, "locked", true)},
              {"HOLD_CONFIRMED", flag(s, "hold_confirmed")},
              {"CAN_RESUME", available && elapsed < .7 && !initializing && !following && !returning &&
                                 flag(s, "mac_stop_only") && flag(s, "vision_independent") &&
                                 mode == "stopped" && flag(s, "locked") && !stop_source.is_null() &&
                                 !flag(s, "restart_pending") && !flag(s, "fatal") && flag(s, "can_resume")},
              {"CAN_RESTART", available && flag(s, "can_restart") && mode == "vision"},
              {"RESTART_PENDING", flag(s, "restart_pending")},
              {"SERVICE_RESTART_MS", field(c, "service_restart_ms")},
              {"RUNTIME_ID", field(s, "runtime_id")},
              {"CONTROL_EPOCH", field(s, "epoch")},
              {"CONTROL_SAMPLE", sample == 0 ? Json(nullptr) : sample},
              {"RETURNING", returning},
              {"RETURN_HEAD_SUPPORTED", true},
              {"HOME_AVAILABLE", flag(s, "home_available")},
              {"HOME_CUSTOM", flag(s, "home_custom")},
              {"HOME_REVISION", optional(c, "home_revision", 0)},
              {"HOME_SAVING", saving},
              {"HOME_SAVE_ERROR", flag(c, "home_save_error")},
              {"CAN_SET_HOME", home_controls && flag(s, "can_set_home")},
              {"RETURN_STATE", optional(s, "return_state", "idle")},
              {"CAN_PAUSE_HOME", home_controls && flag(s, "can_pause_home")},
              {"CAN_PAUSE_MODEL", home_controls && flag(s, "can_pause_model")},
              {"CAN_PAUSE_SIDES", home_controls && flag(s, "can_pause_sides")},
              {"INITIALIZING", initializing},
              {"RUNTIME_READY", runtime},
              {"WRITE_FAULTS", optional(c, "write_faults", 0)},
              {"LAST_WRITE_FAULT", field(c, "last_write_fault")},
              {"FINGER_FAULT", field(c, "finger_fault")},
              {"FINGER_WAIT_MS", field(c, "finger_wait_ms")},
              {"TRACKING_HOLD", flag(s, "tracking_hold")},
              {"TRACKING_RECOVERY", flag(s, "tracking_recovery")},
              {"TRACKING_BUSY_REJECTIONS", optional(c, "tracking_busy_rejections", 0)},
              {"TRACKING_REPLACEMENTS", optional(c, "tracking_replacements", 0)},
              {"TRACKING_REPLACEMENT_STOPS", optional(c, "tracking_replacement_stops", 0)},
              {"FIRST_FEEDBACK_EXPIRY", field(c, "first_feedback_expiry")},
              {"ACK_PEAK_MS", field(c, "ack_peak_ms")},
              {"IK_PEAK_MS", field(c, "ik_peak_ms")},
              {"IK_INPUT_PEAK_MS", field(c, "ik_input_peak_ms")},
              {"START", following},
              {"READY", (ready || following) && flag(s, "ready")},
              {"STOP", stopping},
              {"RECORD_RUNNING", recording},
              {"PAUSED", !following && flag(s, "hold_confirmed")},
              {"CONTROL_PHASE", mode},
              {"CONTROL_REASON", reason},
              {"GAIT_REASON", field(s, "gait_reason")},
              {"MODE_PROGRESS", field(s, "mode_progress")},
              {"MODE_ISSUE", issue ? Json(issue) : Json(nullptr)},
              {"MANUAL_MODE", optional(s, "manual_mode", "off")},
              {"PENDING_MODE", field(s, "pending_mode")},
              {"MODE_SWITCHING", flag(s, "mode_switching")},
              {"MODE_CONTROL_V2", flag(s, "mode_control_v2")},
              {"MANUAL_READY", flag(s, "manual_ready")},
              {"VISION_OWNS_MODE", flag(s, "vision_owns_mode")},
              {"VISION_CAN_TAKEOVER", available && !saving && flag(s, "vision_can_takeover")},
              {"MOVING", flag(s, "moving") || flag(s, "base_moving")},
              {"HEAD_FOLLOW", flag(s, "head_follow")},
              {"CAN_VISION", flag(s, "can_vision")},
              {"FINGER_FAULT_MASK", optional(s, "finger_fault_mask", 0)},
              {"VISION_ARMS_ONLY", flag(s, "vision_arms_only")},
              {"VISION_START_CODE", start_reason},
              {"VISION_TARGET_FRESH", flag(s, "vision_target_fresh")},
              {"VISION_START_ISSUE", start_issue ? Json(start_issue) : Json(nullptr)},
              {"TRACKING_FRESH", flag(s, "vision_online")}};
    const auto &progress = field(c, "progress");
    const auto proc = port && fresh                                            ? "running"
                      : (port || progress == "starting" || flag(c, "running")) ? "starting"
                      : progress == "error"                                    ? "error"
                                                                               : "stopped";
    return {{"proc", proc},
            {"progress", progress},
            {"error", field(c, "error")},
            {"managed", optional(c, "managed", "systemd")},
            {"systemd_unit", optional(c, "systemd_unit", "g1-runtime@standby.service")},
            {"teleop_port", port},
            {"hb", h},
            {"hb_age", elapsed},
            {"ready", fresh && flag(h, "READY")},
            {"following", following && !stopping},
            {"returning", returning},
            {"paused", !returning && (flag(h, "PAUSED") || (flag(h, "READY") && !following))},
            {"recording", fresh && recording},
            {"raw_dir", optional(c, "raw_dir", "")},
            {"dataset_dir", optional(c, "dataset_dir", "")},
            {"record_frames", optional(c, "record_frames", 0)},
            {"record_dropped", optional(c, "record_dropped", 0)},
            {"raw_episodes", optional(c, "raw_episodes", 0)},
            {"lerobot_episodes", optional(c, "lerobot_episodes", 0)},
            {"last_convert", field(c, "last_convert")},
            {"log_path", field(c, "log_path")},
            {"version", launcher_version}};
}

Reply vision_route(const std::string &method, const std::string &target, const std::string &peer,
                   const Json &headers, const Json &status, const Json &context,
                   const std::function<Json(const std::string &)> &command,
                   const std::function<void(const Json &)> &power) {
    const Reply deny{403, {{"ok", false}, {"msg", "Request unavailable"}}};
    if (method == "GET" && (target == "/health" || target == "/"))
        return {200, {{"ok", true}, {"version", launcher_version}}};

    const bool local = peer == "127.0.0.1";
    const bool monitor = valid_peer(peer, field(context, "monitor_ip"));
    const bool is_state = method == "GET" && target == "/state";
    if (local || monitor) {
        if (!is_state)
            return deny;
    } else if (!valid_peer(peer, field(context, "vision_ip")))
        return deny;
    std::string metadata;
    bool length_seen = false;
    if (!headers.is_object() && !headers.is_null())
        return deny;
    for (const auto &[key, value] : headers.items()) {
        std::string name = key;
        for (auto &c : name)
            if (c >= 'A' && c <= 'Z')
                c = static_cast<char>(c - 'A' + 'a');
        if (name == "origin" || name == "sec-fetch-site" || name == "referer" || name == "forwarded" ||
            name == "x-forwarded-for" || name == "transfer-encoding")
            return deny;
        if (name == "content-length") {
            if (length_seen || value != "0")
                return {400, deny.second};
            length_seen = true;
        }
        if (name == "x-g1-vision-power" && value.is_string())
            metadata = value.get<std::string>();
    }
    if (is_state) {
        auto state = vision_state(status, context);
        if (monitor) {
            Json minimal;
            for (const auto *key :
                 {"proc", "ready", "paused", "returning", "following", "recording", "hb_age", "version"})
                minimal[key] = state.at(key);
            for (const auto *key : {"G1_SUPERVISED", "STOP"})
                minimal["hb"][key] = state.at("hb").at(key);
            return {200, minimal};
        }
        if (!local && power)
            power(power_reading(metadata));
        return {200, state};
    }
    auto respond = [](bool ok, const char *msg) -> Reply { return {200, {{"ok", ok}, {"msg", msg}}}; };
    auto forward = [&](const std::string &text) -> Reply {
        if (command) {
            try {
                auto result = command(text);
                if (field(result, "ok").is_boolean())
                    return {200, std::move(result)};
            } catch (const std::exception &) {
                // Do not retry an operation or expose a runtime exception in the response.
            }
        }
        return respond(false, "机载端未确认请求");
    };
    // The paired headset can stop any control source without a fresh epoch or tracking.
    if (method == "POST" && target == "/cmd?c=CMD_ESTOP")
        return forward("CMD_ESTOP");
    if (method == "POST" && target == "/cmd?c=CMD_HEAD_OFF")
        return forward("CMD_HEAD_OFF");
    if (method == "GET" && target == "/cmd?c=CMD_PAUSE")
        return forward("CMD_PAUSE");
    if (method == "POST" && (target == "/record/start" || target == "/record/stop")) {
        if (target == "/record/start") {
            if (flag(context, "recording"))
                return respond(true, "已在录制中");
            if (!flag(status, "vision_following"))
                return respond(false, "请先「开始跟随」，再开始录制");
        } else if (!flag(context, "recording"))
            return respond(true, "当前没有在录制");
        return forward("CMD_RECORD_TOGGLE");
    }
    constexpr std::string_view prefix = "/cmd?c=";
    if (method == "POST" && target.size() <= 80 && target.rfind("/cmd?c=CMD_SERVICE_RESTART.", 0) == 0) {
        const auto wire = target.substr(prefix.size());
        const auto fields = service_restart_fields(wire);
        if (fields.empty())
            return deny;
        const auto &ms = field(context, "service_restart_ms");
        if (!ms.is_number_integer() || fields.at("runtime_id") != field(status, "runtime_id") ||
            fields.at("epoch") != field(status, "epoch") || fields.at("service_restart_ms") > ms ||
            ms.get<std::uint64_t>() - fields.at("service_restart_ms").get<std::uint64_t>() > 2000)
            return respond(false, "重启请求已过期或服务不可用，请刷新状态");
        return forward(wire);
    }
    if (target.compare(0, prefix.size(), prefix) != 0 || target.size() > 64)
        return deny;
    const auto wire = target.substr(prefix.size());
    const auto dot = wire.find('.');
    if (dot == std::string::npos)
        return deny;
    const auto token = wire.substr(0, dot);
    const bool restart = token == "CMD_RESTART";
    const bool resume = token == "CMD_RESUME";
    const bool headset = headset_mode(token) ||
                         token == "CMD_HEAD_ON" || token == "CMD_HEAD_OFF";
    if (!(method == "GET" && (token == "CMD_START" || token == "CMD_START_ARMS")) &&
        !(method == "POST" && (token == "CMD_PAUSE_HOME" || token == "CMD_PAUSE_MODEL" ||
                               token == "CMD_PAUSE_SIDES" || token == "CMD_SET_HOME" || resume || restart || headset)))
        return deny;
    const auto next = wire.find('.', dot + 1);
    std::uint64_t epoch = 0, sample = 0;
    if (next == std::string::npos || !parse_id(wire.substr(dot + 1, next - dot - 1), epoch) ||
        !parse_id(wire.substr(next + 1), sample))
        return deny;
    if (resume) {
        auto state = vision_state(status, context);
        if (!current_request(state, epoch, sample) || state.at("hb").at("CAN_RESUME") != true)
            return respond(false, "当前无法恢复待命，请核对机载状态");
        return forward(wire);
    }
    if (!restart)
        return forward(wire);
    if (!restart_allowed(status, vision_state(status, context), epoch, sample))
        return respond(false, "维护重启条件不满足，请核对机载状态与授权");
    if (forward(wire).second.at("ok") != true)
        return respond(false, "机载端未确认维护重启，请核对状态，勿重复提交");
    return respond(true, "机载端已受理维护重启请求");
}
} // namespace g1
