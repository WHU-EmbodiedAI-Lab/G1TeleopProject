#pragma once
#include "g1/preview.hpp"
#include <nlohmann/json.hpp>
#include <chrono>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

namespace g1 {

// A decoded Swift event keeps its layout. HAND_MOVE has
// {"ts":123,"etype":"HAND_MOVE","key":"hands","value":{"left":[400 numbers],
// "right":[400 numbers],"leftState":{...},"rightState":{...}}}.
// xyz32-v1 also accepts two 88-number arrays. The wrist keeps its full matrix.
// The next 24 XYZ triples expand into the translation columns of 24 zero-filled matrices.
// CAMERA_MOVE uses value.camera.matrix (16 numbers). These are column-major
// OpenXR transforms in metres. Only the wrist must have a full rotation.
// A rejected packet throws std::invalid_argument; never renew tracking on it.
nlohmann::json parse_vuer(const std::vector<std::uint8_t> &packet);

struct CameraRequest {
    int status;
    std::string name; // empty on an authenticated /health request
    int fps;
    bool local_record = false;
    PreviewQuality quality = PreviewQuality::legacy;
    bool automatic = false;
};
CameraRequest camera_request(const std::string &target, const std::string &authorization,
                             const std::string &token, bool loopback = false);

// Allow one further frame to overlap the previous frame's round trip in fast mode.
class CameraAck {
  public:
    bool take(unsigned limit = 1);
    bool receive(const std::string &text);
    unsigned in_flight() const;

  private:
    mutable std::mutex mutex_;
    unsigned outstanding_ = 0;
};

// One shared in-process copy, for the Mac role only. No data survives restart.
class VisionPower {
  public:
    using Clock = std::chrono::steady_clock;
    void record(const nlohmann::json &reading, Clock::time_point now = Clock::now());
    nlohmann::json snapshot(Clock::time_point now = Clock::now()) const;

  private:
    mutable std::mutex mutex_;
    int battery_ = -1;
    std::string power_;
    Clock::time_point stamp_{};
};

nlohmann::json vision_state(const nlohmann::json &status, const nlohmann::json &context);
// Explicit, epoch-scoped POST requests only. Never infer a selection from tracking.
const char *headset_mode(const std::string &verb);
// Returns nullptr for normal states and unknown internal codes.
const char *mode_message(const std::string &issue);
// Canonical, explicitly confirmed POST only. Empty on malformed input.
nlohmann::json service_restart_fields(const std::string &wire);

// target includes the original query. The HTTP layer must reject duplicate
// headers and actual bodies. command gets a canonical CMD_* IPC token, returns
// {"ok":bool,"msg":string}, and must recheck authority under the arbiter lock.
std::pair<int, nlohmann::json>
vision_route(const std::string &method, const std::string &target, const std::string &peer,
             const nlohmann::json &headers, const nlohmann::json &status, const nlohmann::json &context,
             const std::function<nlohmann::json(const std::string &)> &command = {},
             const std::function<void(const nlohmann::json &)> &power = {});
} // namespace g1
