#include "g1/runtime.hpp"
#include "g1/deepseek.hpp"
#include <condition_variable>
#include "g1/vision.hpp"
#include "g1/motion.hpp"
#include "g1/n17.hpp"
#include "g1/episode.hpp"
#include "g1/episode_export.hpp"
#include "g1/record_telemetry.hpp"
#include "g1/jpeg_size.hpp"
#include <openssl/evp.h>
#include <openssl/sha.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <limits>
#include <mutex>
#include <regex>
#include <thread>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;
namespace g1 {
namespace {
using namespace std::chrono_literals;
using Lock = std::lock_guard<std::mutex>;
using Clock = std::chrono::steady_clock;
std::string base64(const Bytes &b) {
    std::string s(4 * ((b.size() + 2) / 3) + 1, '\0');
    int n = EVP_EncodeBlock(reinterpret_cast<unsigned char *>(s.data()), b.data(), int(b.size()));
    if (n < 1)
        throw std::runtime_error("jpeg_encoding");
    s.resize(n);
    return s;
}
std::string digest(const Bytes &b) {
    unsigned char h[32];
    SHA256(b.data(), b.size(), h);
    const char *hex = "0123456789abcdef";
    std::string r;
    for (auto x : h) {
        r += hex[x >> 4];
        r += hex[x & 15];
    }
    return r;
}
Reply failure(int code, const char *reason) { return {code, {{"error", reason}}}; }
struct FingerRange {
    double lo, hi;
    static std::optional<FingerRange> read(const Json &ranges, size_t i) {
        if (!ranges.is_array() || ranges.size() != 12)
            return std::nullopt;
        const auto &pair = ranges.at(i);
        if (!pair.is_array() || pair.size() != 2 || !pair[0].is_number() || !pair[1].is_number())
            return std::nullopt;
        const double lo = pair[0], hi = pair[1];
        constexpr double max_float = std::numeric_limits<float>::max();
        if (!(std::abs(lo) <= max_float && std::abs(hi) <= max_float) ||
            std::abs(hi - lo) < .001 || static_cast<float>(lo) == static_cast<float>(hi))
            return std::nullopt;
        return FingerRange{lo, hi};
    }
    std::optional<double> normalized(double rad) const {
        // Accept exactly the float32 representations of both endpoints.
        if (rad == static_cast<float>(lo))
            rad = lo;
        else if (rad == static_cast<float>(hi))
            rad = hi;
        if (!(rad >= std::min(lo, hi) && rad <= std::max(lo, hi)))
            return std::nullopt;
        const double q = (rad - lo) / (hi - lo);
        if (!(q >= 0 && q <= 1))
            return std::nullopt;
        return q;
    }
};
Json fields(const Arm &q, const std::array<Fingers, 2> &hands) {
    auto part = [](Json data) {
        return Json{{"qpos", std::move(data)}, {"qvel", Json::array()}, {"torque", Json::array()}};
    };
    return {{"left_arm", part(std::vector<double>(q.begin(), q.begin() + 7))},
            {"right_arm", part(std::vector<double>(q.begin() + 7, q.end()))},
            {"left_ee", part(hands[0])},
            {"right_ee", part(hands[1])},
            {"body", {{"qpos", Json::array()}}}};
}
int episode_count(const std::string &path, const std::string &ext) {
    if (path.empty())
        return 0;
    int count = 0;
    std::error_code e;
    for (std::filesystem::recursive_directory_iterator it(path, e), end; !e && it != end; it.increment(e)) {
        if (ext == "data.json" ? it->path().filename() == "data.json" : it->path().extension() == ext)
            ++count;
        if (it.depth() >= 2)
            it.disable_recursion_pending();
    }
    return count;
}
bool convert(const Json &cfg) {
    std::vector<std::string> args{cfg.at("converter"),   "--raw",  cfg.at("raw_dir"), "--out",
                                  cfg.at("dataset_dir"), "--task", cfg.at("task")};
    if (args[0].empty() || args[0][0] != '/')
        return false;
    std::vector<char *> v;
    for (auto &a : args)
        v.push_back(a.data());
    v.push_back(nullptr);
    pid_t pid;
    int status;
    if (posix_spawn(&pid, v[0], nullptr, nullptr, v.data(), environ))
        return false;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return false;
    return WIFEXITED(status) && !WEXITSTATUS(status);
}
} // namespace
struct Runtime::State {
    Json cfg;
    Device &device;
    CameraSource camera;
    Storage &storage;
    Control ctrl;
    Motion motion;
    EpisodeWriter recorder;
    EpisodeExport recordings;
    // Repeated stop requests invalidate epochs even while already locked.
    // Freeze once per latch, and re-arm only on an accepted resume/reset.
    bool saved_stop = false, restored_stop = false;
    std::atomic<unsigned> capture_errors{0};
    VisionPower power;
    std::unique_ptr<N17> model, model12000;
    std::optional<Hands> start12000;
    // Use the same calibration for live alignment and an explicit reset.
    std::optional<Hands> initial_hands() const {
        if (!model12000 || !cfg.contains("calibrated_hand_ranges"))
            return std::nullopt;
        constexpr Fingers start{.08, .03, .11, .11, .11, .11};
        Hands result{};
        for (size_t i = 0; i < 12; ++i) {
            const auto range = FingerRange::read(cfg.at("calibrated_hand_ranges"), i);
            if (!range)
                return std::nullopt;
            const auto q = range->normalized(start[i % 6]);
            if (!q)
                return std::nullopt;
            result[i / 6][i % 6] = *q;
        }
        return result;
    }
    const char *profile12000_error = "checkpoint_12000_unavailable";
    std::mutex mu;
    bool capture_home = false, maintenance = false;
    bool service_restart = false;
    std::atomic<bool> running{false}, reboot_service{false}, convert_pending{false};
    std::thread motor, solver, archive, sampler, planner;
    struct Request {
        Id epoch, sample;
        std::string instruction;
        double limit;
    };
    std::condition_variable plan_ready;
    std::optional<Request> request;
    bool planning = false;
    Planner plan;
    Json head, hands, context = Json::object();
    Json first_write_fault;
    const double boot = monotonic();
    double hand_t = -INFINITY, head_t = -INFINITY, last_tick = -INFINITY, send_t = -INFINITY;
    std::optional<Reading> latest;
    std::optional<std::array<double, 29>> activation_pose;
    std::optional<Output> permitted;
    std::optional<Arm> pending_home;
    Id home_revision = 0;
    std::uint64_t tracking_replacements = 0, tracking_replacement_stops = 0, tracking_busy_rejections = 0;
    bool skipped_write = false;
    struct Measurement {
        Id epoch, sample;
        Reading data;
    };
    std::deque<Measurement> history;
    std::deque<Json> observations;
    double n17_since = -INFINITY;
    State(Json c, Device &d, CameraSource f, Storage &key, bool managed, Planner provider)
        : cfg(std::move(c)), device(d), camera(std::move(f)), storage(key),
          ctrl(d.simulation(), monotonic(), 0, 0, cfg.value("vision_independent", true),
               cfg.value("mac_stop_only", true)),
          motion(cfg.at("assets")), recorder(cfg.at("raw_dir")), recordings(cfg.at("raw_dir")),
          plan(provider ? provider : deepseek_plan) {
        if (cfg.value("n17_enabled", false)) {
            const auto path = cfg.at("n17_stats").get<std::string>();
            model = std::make_unique<N17>(path);
            // A bad or incomplete optional profile disables only that model.
            // Never substitute the front-only model's percentiles.
            const auto profile = std::filesystem::path(path).parent_path() / "checkpoint-12000-stats.json";
            std::error_code ec;
            if (std::filesystem::is_regular_file(profile, ec)) {
                try {
                    auto adapter = std::make_unique<N17>(profile.string());
                    for (int i = 0; i < 12; ++i)
                        if (!adapter->learned_finger(i))
                            throw std::invalid_argument("incomplete_hand_profile");
                    model12000 = std::move(adapter);
                } catch (const std::invalid_argument &) {
                    profile12000_error = "checkpoint_12000_stats_invalid";
                }
            }
        }
        start12000 = initial_hands();
        if (storage.has_custom_home()) {
            auto pose = storage.custom_home();
            if (pose.is_array()) {
                ctrl.boot_home(pose.get<Arm>(), true);
                home_revision = 1;
            } else {
                ctrl.boot_home(std::nullopt);
                context["home_save_error"] = true;
            }
        } else {
            auto home = storage.home();
            if (home == false)
                capture_home = true;
            else if (home.is_array())
                ctrl.boot_home(home.get<Arm>());
            else
                ctrl.boot_home(std::nullopt);
        }
        maintenance = storage.locked();
        if (maintenance)
            ctrl.fault("maintenance_lock", monotonic());
        else if (!d.simulation() && cfg.value("mac_stop_only", true)) {
            // Read before starting the writer or accepting client traffic.
            // Do not create a second recording of the same incident.
            const auto reason = storage.saved_emergency();
            if (!reason.empty()) {
                if (reason == "mac_stop")
                    ctrl.handle("mac", "stop", Json::object(), monotonic());
                else
                    ctrl.command("CMD_ESTOP", 0, 0, monotonic());
                saved_stop = restored_stop = true;
            }
        }
        if (managed)
            ctrl.allow_restart();
        ctrl.on_revoke([this] {
            permitted.reset();
            skipped_write = false;
        });
        ctrl.on_manual_hold([this] {
            // Keep repeating only the last published arm/waist hold until
            // the next control step. Never replay the cancelled finger goal.
            if (permitted && permitted->source == "manual" && permitted->epoch == ctrl.epoch())
                permitted->hands.reset();
            else
                permitted.reset();
        });
        for (auto name : {"vision_ip", "monitor_ip", "raw_dir", "dataset_dir"})
            context[name] = cfg.value(name, "");
        context["teleop_port"] = false;
        context["managed"] = managed ? "systemd" : "manual";
        if (!managed)
            context["systemd_unit"] = nullptr;
        context["write_faults"] = 0;
        ctrl.allow_deepseek(!device.simulation() && (provider || deepseek_available()));
    }
    ~State() { stop(); }
    void stop() {
        std::string latch;
        bool needs_review = false;
        {
            Lock guard(mu);
            if (running) {
                ctrl.shutdown_manual(monotonic(), [this](Output &o) { return publish(o, true); });
                // The controller can still fault while the final HTTP reply
                // is being delivered or the SDK writer is relinquished.
                if (!device.simulation() && cfg.value("mac_stop_only", true) && !maintenance) {
                    const auto state = ctrl.status(monotonic());
                    const auto reason = state.at("reason").get<std::string>();
                    if (state.at("locked") == true && state.at("fatal") == false &&
                        (reason == "mac_stop" || reason == "vision_stop_emergency"))
                        latch = reason;
                    else
                        needs_review = service_restart;
                }
            }
            running = false;
        }
        plan_ready.notify_one();
        for (auto p : {&motor, &solver, &archive, &sampler, &planner})
            if (p->joinable())
                p->join();
        if (needs_review || !latch.empty()) {
            try {
                if (needs_review)
                    storage.persist_lock();
                else
                    storage.keep_emergency(latch);
            } catch (const std::exception &e) {
                std::fprintf(stderr, "Failed to persist shutdown lock: %s\n", e.what());
            }
        }
    }
    void start() {
        if (running.exchange(true))
            throw std::logic_error("already_started");
        context["teleop_port"] = true;
        motor = std::thread([this] { drive(); });
        solver = std::thread([this] { solve(); });
        archive = std::thread([this] { maintenance_loop(); });
        sampler = std::thread([this] { sample_loop(); });
        planner = std::thread([this] {
            std::unique_lock<std::mutex> lock(mu);
            while (running) {
                plan_ready.wait(lock, [&] { return !running || request.has_value(); });
                if (!running)
                    break;
                const Request job = std::move(*request);
                request.reset();
                lock.unlock();
                const auto action = plan(job.instruction, job.limit);
                lock.lock();
                planning = false;
                if (running)
                    ctrl.finish_deepseek(job.epoch, job.sample, action, monotonic(), latest ? &*latest : nullptr);
            }
        });
    }
    // Call after revoking motor authority. Retries and requests from the other
    // console acknowledge the same latched stop without creating duplicate clips.
    void save_stop(double t, const char *source) noexcept {
        if (saved_stop)
            return;
        try {
            recorder.emergency(t, source);
            saved_stop = true;
        } catch (...) {
            ++capture_errors;
        }
    }
    bool may_resume() {
        if (!running || maintenance || convert_pending || pending_home)
            return false;
        const auto r = recorder.status();
        return !r.at("recording").get<bool>() && !r.at("flushing").get<bool>();
    }
    // Both authenticated recovery routes hold mu from the last check until
    // all previous tracking and inference inputs have been invalidated.
    bool finish_resume(double now) {
        if (restored_stop) {
            try {
                storage.clear_emergency();
                restored_stop = false;
            } catch (...) {
                ctrl.fault("review_clear_failed", monotonic(), true);
                return false;
            }
        }
        saved_stop = false;
        hands = head = nullptr;
        hand_t = head_t = -INFINITY;
        observations.clear();
        n17_since = now;
        return true;
    }
    bool set_recording(bool start, const std::string &source) {
        auto r = recorder.status();
        if (start == r.at("recording").get<bool>())
            return true;
        if (!start) {
            if (!recorder.stop())
                return false;
            if (!cfg.value("converter", "").empty())
                convert_pending = true;
            return true;
        }
        if (!running || maintenance || ctrl.restarting() || convert_pending || pending_home ||
            r.at("flushing").get<bool>())
            return false;
        if (source == "vision" && !(ctrl.following() && ctrl.ready_for_io()))
            return false;
        return recorder.start(cfg.value("task", "G1 teleoperation"), source);
    }
    // The camera workers deliver every exposure independently. This thread
    // samples the latest control/feedback pair even before arm activation, in
    // hold, in API mode and after the headset disconnects.
    void sample_loop() {
        auto next = Clock::now();
        const auto period = std::chrono::nanoseconds(33333333);
        const auto dir = cfg.value("tactile_dir", "");
        while (running) {
            try {
                if (device.simulation()) {
                    // In-memory fixtures have no capture worker.
                    for (const std::string name : {"front", "left", "right"}) {
                        auto img = camera(name == "front" ? "full" : name + "_full");
                        if (img.jpeg)
                            recorder.image(name, img);
                    }
                }
                std::optional<Reading> reading;
                std::optional<Output> command;
                std::optional<std::array<double, 29>> base;
                Json state;
                double now;
                {
                    Lock guard(mu);
                    now = monotonic();
                    if (latest && fresh(now, latest->body.stamp, .1)) {
                        reading = latest;
                        base = activation_pose;
                        state = ctrl.status(now);
                        if (permitted && permitted->epoch == ctrl.epoch() && fresh(now, send_t, .10) &&
                            now < permitted->valid_until)
                            command = permitted;
                    }
                }
                if (reading) {
                    const auto &r = *reading;
                    auto touch = dir.empty() ? Json::object() : tactile(dir, int64_t(now * 1e9), true);
                    auto telemetry = record_telemetry(r, touch, now, command);
                    for (auto key : {"epoch", "sample", "mode", "manual_mode", "reason", "finger_fault_mask",
                                     "finger_fault_paused_vla", "arm_sdk_weight"})
                        telemetry[key] = state.at(key);
                    Json item = {{"states", fields(r.body.q, r.fingers)},
                                 {"actions", fields(command ? command->q : r.body.q,
                                                    command && command->hands ? *command->hands : r.fingers)},
                                 {"action_source", command ? command->source : "measured"},
                                 {"hand_commanded", bool(command && command->hands)},
                                 {"telemetry", std::move(telemetry)}};
                    for (int i = 0; i < 2; ++i) {
                        if (fresh(now, r.hand_stamp[i], .25))
                            continue;
                        auto hand = i == 0 ? "left_ee" : "right_ee";
                        item["states"][hand]["qpos"] = Json::array();
                        if (!command || !command->hands)
                            item["actions"][hand]["qpos"] = Json::array();
                    }
                    if (r.body.joints) {
                        const auto &j = *r.body.joints;
                        const auto &a = base && command && !command->arm_sdk ? *base : j;
                        item["states"]["body"]["qpos"] = std::vector<double>(j.begin(), j.begin() + 15);
                        item["actions"]["body"]["qpos"] = command && command->lower
                            ? Json(*command->lower) : Json(std::vector<double>(a.begin(), a.begin()+15));
                        if (command && command->arm_sdk && command->waist && command->arm_weight > 0) {
                            auto &body = item["actions"]["body"]["qpos"];
                            for (int k = 0; k < 3; ++k)
                                body[12 + k] = command->waist->at(k);
                        }
                    }
                    recorder.capture(std::move(item), now);
                }
            } catch (...) {
                ++capture_errors;
            }
            next += period;
            if (next <= Clock::now())
                next = Clock::now() + period;
            std::this_thread::sleep_until(next);
        }
    }
    void maintenance_loop() {
        double counted = -INFINITY;
        bool reported = false;
        while (running) {
            bool restarting = false;
            std::string latch;
            Json report;
            std::optional<Arm> save;
            {
                Lock guard(mu);
                restarting = ctrl.restarting();
                if (restarting && service_restart && !maintenance && cfg.value("mac_stop_only", true)) {
                    const auto state = ctrl.status(monotonic());
                    const auto reason = state.at("reason").get<std::string>();
                    if (state.at("fatal") == false && (reason == "mac_stop" || reason == "vision_stop_emergency"))
                        latch = reason;
                }
                save = pending_home;
                if (!reported && !first_write_fault.is_null()) {
                    report = first_write_fault;
                    reported = true;
                }
            }
            // Never perform journal I/O on the writer thread or under its lock.
            if (reported && !report.is_null())
                std::fprintf(stderr, "first_write_fault %s\n", report.dump().c_str());
            if (save) {
                // Keep fsync away from the writer, the stop route and the XR stream.
                bool saved = false;
                try {
                    storage.save_custom_home(*save);
                    saved = true;
                } catch (...) {
                }
                Lock guard(mu);
                if (saved) {
                    ctrl.boot_home(*save, true);
                    ++home_revision;
                }
                context["home_save_error"] = !saved;
                pending_home.reset();
            }
            if (restarting) {
                try {
                    if (!latch.empty()) {
                        storage.keep_emergency(latch);
                        if (storage.saved_emergency() != latch)
                            throw std::runtime_error("restart_latch_mismatch");
                    } else {
                        // A legacy maintenance request or a driver fault must
                        // never become a resumable software stop.
                        storage.persist_lock();
                    }
                    // Closing a raw episode and emergency/live clips is async.
                    // Don't run a new conversion while draining the writer.
                    while (running) {
                        const auto r = recorder.status();
                        if (r.at("flushing") == false && r.at("emergency_flushing") == false &&
                            r.at("live_flushing") == false)
                            break;
                        std::this_thread::sleep_for(25ms);
                    }
                    if (!latch.empty()) {
                        Lock guard(mu);
                        const auto state = ctrl.status(monotonic());
                        if (state.at("fatal") == true || state.at("reason") != latch)
                            continue; // Persist the stronger lock on the next pass.
                    }
                    reboot_service = true;
                    return;
                } catch (...) {
                    Lock guard(mu);
                    service_restart = false;
                    ctrl.restart_failed(monotonic());
                }
            }
            bool should_convert = false;
            if (convert_pending) {
                Lock guard(mu);
                auto status = recorder.status();
                if (!status.at("recording").get<bool>() && !status.at("flushing").get<bool>()) {
                    convert_pending = false;
                    counted = -INFINITY;
                    if (status.at("error") != "" || status.at("frames").get<size_t>() < 10)
                        context["last_convert"] = {{"ok", false}, {"skipped", true},
                                                  {"reason", status.at("error") != "" ? status.at("error") : Json("too_short")}};
                    else
                        should_convert = true;
                }
            }
            // Never wait for a subprocess with the controller mutex held.
            if (should_convert) {
                auto ok = convert(cfg);
                Lock guard(mu);
                context["last_convert"] = {{"ok", ok}};
                counted = -INFINITY;
            }
            if (monotonic() - counted > 3) {
                auto a = episode_count(cfg.at("raw_dir"), "data.json");
                auto b = episode_count(cfg.value("dataset_dir", "") + "/data", ".parquet");
                Lock guard(mu);
                context["raw_episodes"] = a;
                context["lerobot_episodes"] = b;
                counted = monotonic();
            }
            std::this_thread::sleep_for(50ms);
        }
    }
    void event(Json msg) {
        // Return and standby do not run the IK solver. Check geometry here, before renewing
        // the tracking clock in any phase. Keep parsing and matrix work off the writer lock.
        const double received = monotonic();
        const bool disconnected = msg.is_null();
        const bool hand = msg.contains("etype") && msg.at("etype") == "HAND_MOVE";
        const bool valid = !disconnected && Motion::valid_event(msg);
        Lock guard(mu);
        const double t = monotonic();
        if (msg.contains("return_epoch")) {
            // Scoped camera samples are solely evidence of live VR during an
            // accepted return. Keep them out of all ordinary tracking caches.
            ctrl.return_head(msg.at("return_runtime").get<Id>(), msg.at("return_epoch").get<Id>(),
                             msg.at("ts").get<Id>(), valid, received, t);
            return;
        }
        if (!valid || !fresh(t, received, .25) || (hand && !fresh(t, head_t, .25))) {
            hands = nullptr;
            hand_t = -INFINITY;
            if (!hand) {
                head = nullptr;
                head_t = -INFINITY;
            }
            ctrl.pulse(received, false, t, !disconnected);
            return;
        }
        if (!hand) {
            if (!ctrl.headset_frame(msg, received, t))
                return;
            head = std::move(msg);
            head_t = received;
            return;
        }
        hands = std::move(msg);
        hand_t = received;
        ctrl.pulse(received, true, t);
    }
    Json restart_ticket(double t) const {
        return running && ctrl.service_restart_available() ? Json(Id(t * 1000)) : Json(nullptr);
    }
    // Both transports enter here with mu held. The timestamp is from PC2,
    // not from the motor stream or a client clock.
    Reply restart_request(const Json &b, bool headset, double now) {
        if (!b.is_object() || b.size() != 4 || !b.contains("confirmed") || b.at("confirmed") != true)
            return failure(400, "invalid_fields");
        for (auto k : {"runtime_id", "epoch", "service_restart_ms"})
            if (!b.contains(k) || !b.at(k).is_number_integer() || b.at(k) <= 0 || b.at(k) > max_id)
                return failure(400, "invalid_fields");
        const auto state = ctrl.status(now);
        const auto ms = b.at("service_restart_ms").get<Id>();
        const Id current = Id(now * 1000);
        if (!running || state.at("runtime_id") != b.at("runtime_id") || ctrl.epoch() != b.at("epoch") ||
            ms > current || current - ms > 2000 || !ctrl.request_service_restart(headset, now))
            return failure(409, "restart_unavailable");
        service_restart = true;
        activation_pose.reset();
        request.reset();
        observations.clear();
        history.clear();
        hands = head = nullptr;
        head_t = hand_t = -INFINITY;
        if (recorder.status().at("recording") == true)
            recorder.stop();
        return {200, ctrl.status(now)};
    }
    Json indicators(double t) {
        auto c = context;
        auto status = recorder.status();
        c["hb_age"] = std::isfinite(last_tick) ? std::max(0., t - last_tick) : 999.;
        c["tracking_busy_rejections"] = tracking_busy_rejections;
        c["tracking_replacements"] = tracking_replacements;
        c["tracking_replacement_stops"] = tracking_replacement_stops;
        c["recording"] = status.at("recording");
        c["record_pending"] = status.at("flushing").get<bool>() || convert_pending.load();
        c["record_frames"] = status.at("frames");
        c["record_dropped"] = status.at("dropped");
        c["activation_claimed"] = ctrl.started();
        c["home_saving"] = pending_home.has_value();
        c["home_revision"] = home_revision;
        c["stopping"] = !running;
        c["service_restart_ms"] = restart_ticket(t);
        c["ready"] = running && status.at("flushing") == false;
        if (status.contains("error") && !status["error"].is_null())
            c["error"] = status.at("error");
        return c;
    }
    Json command(const std::string &msg, const std::string &path = "") {
        static const std::regex form(
            R"(^(CMD_UPPER|CMD_MOBILE|CMD_FULL|CMD_SPORT|CMD_OFF|CMD_CANCEL_MODE|CMD_HEAD_ON|CMD_HEAD_OFF|CMD_START|CMD_START_ARMS|CMD_PAUSE_HOME|CMD_PAUSE_MODEL|CMD_PAUSE_SIDES|CMD_SET_HOME|CMD_RESTART|CMD_RESUME)\.([1-9][0-9]{0,15})\.([1-9][0-9]{0,15})$)");
        std::smatch m;
        bool with_id = std::regex_match(msg, m, form);
        Lock guard(mu);
        double t = monotonic();
        ctrl.expire(t);
        if (msg.rfind("CMD_SERVICE_RESTART.", 0) == 0) {
            const bool accepted = path == "/cmd?c=" + msg &&
                                  restart_request(service_restart_fields(msg), true, t).first == 200;
            return {{"ok", accepted}, {"msg", accepted ? "机载端已受理重启请求" : "状态已变化，请刷新后核对"}};
        }
        if (msg == "CMD_ESTOP") {
            if (path != "/cmd?c=CMD_ESTOP")
                return {{"ok", false}, {"msg", "unavailable"}};
            ctrl.command(msg, 0, 0, t);
            save_stop(t, "vision");
            hands = head = nullptr;
            hand_t = head_t = -INFINITY;
            return {{"ok", true}, {"msg", "ok"}};
        }
        auto r = recorder.status();
        bool recording = r.at("recording"), ok = false;
        if (msg == "CMD_RECORD_TOGGLE") {
            ok = set_recording(path == "/record/start" || (path != "/record/stop" && !recording), "vision");
        } else if (msg == "CMD_STOP") {
            ctrl.fault("ipc_stop", t);
            ok = true;
        } else if (msg == "CMD_HEAD_OFF" && path == "/cmd?c=CMD_HEAD_OFF") {
            ok = ctrl.headset_command(msg, 0, 0, t, device, latest ? &*latest : nullptr);
        } else if (msg == "CMD_PAUSE")
            ok = ctrl.command(msg, 0, 0, t);
        else if (with_id) {
            auto e = std::stoull(m[2]), s = std::stoull(m[3]);
            const auto verb = m[1].str();
            const bool select = headset_mode(verb);
            if (select || verb == "CMD_HEAD_ON" || verb == "CMD_HEAD_OFF" ||
                verb == "CMD_START_ARMS" || (verb == "CMD_START" && ctrl.status(t).at("mode") == "manual")) {
                const bool was_started = ctrl.started();
                if (select && (recording || pending_home || convert_pending || r.at("flushing").get<bool>()))
                    return {{"ok", false}, {"msg", mode_message("recording_busy")}, {"reason", "recording_busy"}};
                std::string issue;
                const auto state = ctrl.status(t);
                if (state.at("locked") == true)
                    issue = state.at("reason").get<std::string>();
                else
                    ok = running && !maintenance && path == "/cmd?c=" + msg && e <= max_id && s <= max_id &&
                         ctrl.headset_command(verb, e, s, t, device, latest ? &*latest : nullptr, &issue);
                if (!was_started && ctrl.started() && latest)
                    activation_pose = latest->body.joints;
                if (ok)
                    return {{"ok", true}, {"msg", "ok"}};
                const auto text = mode_message(issue);
                return {{"ok", false}, {"msg", text ? text : "请核对控制权、追踪与机载就绪状态"},
                        {"reason", issue}};
            }
            bool resume = m[1] == "CMD_RESUME";
            if (m[1] == "CMD_SET_HOME") {
                if (running && !maintenance && !pending_home && !recording && !convert_pending &&
                    !r.at("flushing").get<bool>() && path == "/cmd?c=" + msg &&
                    e <= max_id && s <= max_id && home_revision < max_id) {
                    pending_home = ctrl.capture_pose(e, s, t);
                    if (pending_home) {
                        context["home_save_error"] = false;
                        return {{"ok", true}, {"msg", "ok"}, {"home_revision", home_revision + 1}};
                    }
                }
                return {{"ok", false}, {"msg", "请在跟随中保持双臂稳定，等录制和保存结束"}};
            }
            const bool returning = m[1] == "CMD_PAUSE_HOME" || m[1] == "CMD_PAUSE_MODEL" || m[1] == "CMD_PAUSE_SIDES";
            if (returning) {
                if (!running || maintenance || path != "/cmd?c=" + msg)
                    return {{"ok", false}, {"msg", "unavailable"}};
                if (pending_home || convert_pending)
                    return {{"ok", false}, {"msg", "请等待姿态保存和数据处理结束"}};
            }
            // Only the authenticated POST may resume via the headset route.
            if (e <= max_id && s <= max_id && (!resume || (may_resume() && path == "/cmd?c=" + msg)))
                ok = ctrl.command(m[1], e, s, t, recording || r.at("flushing").get<bool>());
            if (!ok && returning)
                return {{"ok", false}, {"msg", "回位未受理，请确认录制已结束、双臂停稳且追踪与反馈正常"}};
            if (ok && resume)
                ok = finish_resume(t);
        }
        return {{"ok", ok}, {"msg", ok ? "ok" : "unavailable"}};
    }
    Publication publish(Output &o, bool first) {
        const double t = monotonic();
        const Arm requested = o.q;
        WriteTrace trace;
        auto fail = [&](const char *stage) -> Publication {
            context["write_faults"] = context["write_faults"].get<int>() + 1;
            context["last_write_fault"] = stage;
            // A later failed hold must not replace the original failing frame.
            if (first_write_fault.is_null()) {
                const double end = monotonic();
                first_write_fault = {{"stage", stage}, {"source", o.source}, {"epoch", o.epoch},
                                     {"repeat", !first}, {"monotonic_s", t}, {"elapsed_ms", (end - t) * 1000},
                                     {"target_q", requested}, {"effort", o.effort},
                                     {"arm_published", trace.arm_published},
                                     {"hands_published", trace.hands_published}};
                if (latest) {
                    first_write_fault["measured_q"] = latest->body.q;
                    first_write_fault["feedback_ms"] = (end - latest->body.stamp) * 1000;
                    for (auto stamp : latest->hand_stamp)
                        first_write_fault["hand_ms"].push_back(std::isfinite(stamp)
                                                                    ? Json((end - stamp) * 1000)
                                                                    : Json(nullptr));
                }
            }
            return false;
        };
        if (!latest || !fresh(t, latest->body.stamp, .1))
            return fail("arm_feedback_expired");
        auto miss = [&](bool expired) -> Publication {
            const double now = monotonic();
            const bool motion = o.source == "vision" || o.source == "api";
            if (!motion || !fresh(now, latest->body.stamp, .1) || trace.arm_published ||
                trace.hands_published || !permitted || permitted->epoch != o.epoch ||
                (!expired && (skipped_write || !fresh(now, t, .020) || !fresh(now, send_t, .10))))
                return fail(trace.stage);
            // Do not retry the rejected target, publish a finger twice, or extend the old lease.
            // Re-evaluate the previous successful output on the normal writer tick, under the lock.
            permitted->hands.reset();
            if (!expired) {
                skipped_write = true;
                context["write_skips"] = context.value("write_skips", 0u) + 1;
            } else {
                context["expired_skips"] = context.value("expired_skips", 0u) + 1;
            }
            context["last_skip"] = trace.stage;
            return Publication::skipped;
        };
        if (!(t < o.valid_until)) {
            trace.stage = "command_expired";
            return miss(true);
        }
        const bool had_hands = o.hands.has_value();
        if (!latest->filter_hands(o, t))
            return fail("hand_feedback_expired");
        bool written = false;
        try {
            if (o.gravity_scale > 0) {
                trace.stage = "gravity";
                auto g = motion.gravity(o.q).get<Arm>();
                for (size_t i = 0; i < 14; i++)
                    o.effort[i] = o.gravity_scale * g[i];
            }
            trace.stage = "device_write";
            if (!(monotonic() < o.valid_until)) {
                trace.stage = "command_expired";
                return miss(true);
            }
            written = device.write(o, trace);
            if (trace.froze_lower && activation_pose)
                std::copy(trace.frozen_lower.begin(), trace.frozen_lower.end(), activation_pose->begin());
        } catch (...) {
            return fail(trace.stage);
        }
        const double elapsed = monotonic() - t;
        if (!written && (trace.expired_before_send || trace.transport_timeout))
            return miss(trace.expired_before_send);
        if (!written && !trace.late_completion)
            return fail(trace.stage);
        if (elapsed >= .02 || trace.late_completion) {
            // The arm publication actually returned. Never roll back across that write.
            // Accept one bounded overrun only while its original target and feedback are live.
            const double now = monotonic();
            if (skipped_write || !trace.arm_published || trace.hands_published == 1 ||
                (o.source != "vision" && o.source != "api") || !permitted || permitted->epoch != o.epoch ||
                !fresh(now, t, 1. / 30.) || !fresh(now, latest->body.stamp, .1) || !(now < o.valid_until))
                return fail(written ? "publish_timeout" : trace.stage);
            o.hands.reset();
            if (permitted)
                permitted->hands.reset();
            context["late_writes"] = context.value("late_writes", 0u) + 1;
            context["last_skip"] = "late_completion";
            skipped_write = true;
        } else {
            if (skipped_write && !first)
                context["fallback_writes"] = context.value("fallback_writes", 0u) + 1;
            skipped_write = false;
        }
        context["ack_peak_ms"] = std::max(context.value("ack_peak_ms", 0.), 1000 * elapsed);
        if (had_hands && !o.hands) {
            // A repeat is a copy. Do not resurrect the discarded fingers when feedback returns.
            if (!first && permitted)
                permitted->hands.reset();
            const auto *counter = o.source == "vision" ? "vision_hand_skips" : "api_hand_skips";
            context[counter] = context.value(counter, 0u) + 1;
        }
        if (first) {
            permitted = o;
            send_t = t;
        }
        return true;
    }
    // The 250 Hz writer never waits for an incoming pose or a model response.
    // A fresh observation advances the 30 Hz control state at most once.
    void drive() {
        auto next = Clock::now();
        double step_at = monotonic();
        while (running) {
            try {
                Lock guard(mu);
                if (!running)
                    break;
                auto reading = device.poll();
                double t = monotonic();
                double gap = t - last_tick;
                last_tick = t;
                ctrl.expire(t);
                if (reading)
                    latest = reading;
                // Revoke a hand-dependent motion before even a 250 Hz repeat can
                // publish it after either hand drops out.
                ctrl.hand_feedback(latest && latest->hands_valid(t) ? std::optional<Hands>(latest->fingers)
                                                                   : std::nullopt, t);
                const bool started_before_handoff = ctrl.started();
                ctrl.manual_watchdog(t, device, latest ? &*latest : nullptr);
                if (!started_before_handoff && ctrl.started() && latest)
                    activation_pose = latest->body.joints;
                else if (started_before_handoff && !ctrl.started())
                    activation_pose.reset();
                if (ctrl.started() && (!latest || !fresh(t, latest->body.stamp, .10))) {
                    if (!context.contains("first_feedback_expiry"))
                        context["first_feedback_expiry"] = {
                            {"watch_gap_ms", gap * 1000},
                            {"raw_age_ms", latest ? Json((t - latest->body.stamp) * 1000) : Json(nullptr)}};
                    permitted.reset();
                    ctrl.fault("arm_feedback_expired", t);
                } else if (latest && t >= step_at) {
                    step_at += 1. / 30;
                    if (step_at <= t)
                        step_at = t + 1. / 30;
                    auto before = ctrl.epoch();
                    if (ctrl.step(latest->body, t, [this](Output &o) { return publish(o, true); }) &&
                        before == ctrl.epoch()) {
                        history.push_back(
                            {ctrl.epoch(), ctrl.status(monotonic()).at("sample").get<Id>(), *latest});
                        if (history.size() > 48)
                            history.pop_front();
                    }
                } else if (permitted && fresh(t, send_t, .10)) {
                    Output copy = *permitted;
                    if (ctrl.permits(copy, t) && publish(copy, false).result == Publication::failed) {
                        permitted.reset();
                        ctrl.fault("writer_failed", monotonic());
                    }
                }
            } catch (...) {
                Lock guard(mu);
                permitted.reset();
                ctrl.fault("feedback_read_failed", monotonic());
            }
            next += 4ms;
            if (next < Clock::now())
                next = Clock::now() + 4ms;
            std::this_thread::sleep_until(next);
        }
    }
    void solve() {
        Id epoch = 0, revision = 0;
        double used = -INFINITY;
        Arm anchor{};
        unsigned count = 0;
        while (running) {
            std::this_thread::sleep_for(2ms);
            Json h, hands_copy;
            double stamp;
            Frame frame;
            Id e, grant;
            bool activate, persist, headset_activation;
            {
                Lock guard(mu);
                double t = monotonic();
                ctrl.expire(t);
                const bool mac_activation = !ctrl.started() && ctrl.mac_activation_pending();
                const bool track = ctrl.following();
                if ((!track && !mac_activation) || !latest || !fresh(t, latest->body.stamp, .1) ||
                    (track && (!fresh(t, hand_t, .25) || !fresh(t, head_t, .25))))
                    continue;
                e = ctrl.epoch();
                grant = ctrl.vision_revision();
                activate = !ctrl.started() && !ctrl.manual_following();
                headset_activation = track;
                persist = activate && capture_home;
                if (!activate && hand_t <= used)
                    continue;
                h = head;
                hands_copy = hands;
                stamp = hand_t;
                frame = latest->body;
            }
            try {
                if (activate) {
                    if (headset_activation) {
                        {
                            Lock guard(mu);
                            if (!latest || (!latest->hands_valid(monotonic()) && monotonic() - boot < 15) ||
                                !ctrl.leave_standby(e, monotonic()))
                                continue;
                        }
                    } else {
                        // A Mac requested the one-time activation. Recheck that
                        // the request survives a stop or headset takeover first.
                        Lock guard(mu);
                        if (!ctrl.mac_activation_pending())
                            continue;
                    }
                    if (persist)
                        storage.save_home(nullptr);
                    auto authorized = [this, e] {
                        Lock guard(mu);
                        auto t = monotonic();
                        ctrl.expire(t);
                        return running && ctrl.epoch() == e && latest && fresh(t, latest->body.stamp, .1) &&
                               (ctrl.following() || ctrl.mac_activation_pending());
                    };
                    if (!device.prepare(authorized)) {
                        Lock guard(mu);
                        ctrl.fault("debug_mode_unconfirmed", monotonic(), true);
                        continue;
                    }
                    // Verify a new body sample after CheckMode. Keep processing emergency stops and
                    // supervision heartbeats while waiting for the vendor RPC and fresh feedback.
                    auto confirmed = monotonic();
                    while (authorized() && monotonic() - confirmed < .15) {
                        {
                            Lock guard(mu);
                            if (latest->body.stamp > confirmed)
                                break;
                        }
                        std::this_thread::sleep_for(2ms);
                    }
                    std::optional<Arm> home;
                    {
                        Lock guard(mu);
                        if (!running || !latest || latest->body.stamp <= confirmed ||
                            !ctrl.activate(e, monotonic(), [this] { return device.activate(); })) {
                            ctrl.fault("activation_cancelled", monotonic(), true);
                            continue;
                        }
                        home = ctrl.home();
                        capture_home = false;
                        activation_pose = latest->body.joints;
                    }
                    if (persist && home)
                        storage.save_home(*home);
                    continue;
                }
                if (e != epoch || grant != revision) {
                    revision = grant;
                    epoch = e;
                    count = 0;
                    motion.reset();
                    anchor = frame.q;
                }
                used = stamp;
                auto start = monotonic();
                auto v = motion.solve(h, hands_copy, frame.q, frame.dq);
                Output result;
                auto goal = v.at("q").get<Arm>();
                result.gravity_scale = std::min(1., (count + 1) / 60.);
                result.q = vision_ramp(anchor, goal, result.gravity_scale);
                result.hands = std::array<Fingers, 2>{v.at("hand_left").get<Fingers>(),
                                                      v.at("hand_right").get<Fingers>()};
                Lock guard(mu);
                double t = monotonic();
                context["ik_peak_ms"] = std::max(context.value("ik_peak_ms", 0.), (t - start) * 1000);
                context["ik_input_peak_ms"] =
                    std::max(context.value("ik_input_peak_ms", 0.), (start - frame.stamp) * 1000);
                if (e != ctrl.epoch() || grant != ctrl.vision_revision())
                    continue;
                if (!fresh(t, frame.stamp, .1) || !fresh(t, stamp, 2. / 30.)) {
                    // A slow solve must not replace a newer frame or cancel the next solve.
                    context["late_ik_skips"] = context.value("late_ik_skips", 0u) + 1;
                    continue;
                }
                if (ctrl.vision(e, result, stamp, t))
                    ++count;
            } catch (...) {
                Lock guard(mu);
                if (activate)
                    ctrl.fault("activation_failed", monotonic(), true);
                else if (e == ctrl.epoch() && grant == ctrl.vision_revision())
                    ctrl.pulse(stamp, false, monotonic(), true);
            }
            std::this_thread::sleep_for(29ms);
        }
    }
    Json hands_for(const Reading &r, double now) {
        Json result = {{"hand_left", nullptr}, {"hand_right", nullptr}, {"hand_age_ms", nullptr}};
        double age = -1;
        for (int i = 0; i < 2; i++)
            if (fresh(now, r.hand_stamp[i], .25)) {
                result[i ? "hand_right" : "hand_left"] = r.fingers[i];
                age = std::max(age, (now - r.hand_stamp[i]) * 1000);
            }
        if (age >= 0)
            result["hand_age_ms"] = age;
        return result;
    }
    Reply observation(bool triple) {
        const auto &adapter = triple ? model12000 : model;
        if (!adapter)
            return failure(409, profile12000_error);
        if (triple && !cfg.contains("calibrated_hand_ranges"))
            return failure(409, "invalid_calibration");
        // Fetch the original MJPEGs, independent of the display frame rate
        // and quality. Wait at most 600 ms on a cold camera, outside mu.
        const char *sources[] = {"full", "left_full", "right_full"};
        std::array<Image, 3> images;
        const int count = triple ? 3 : 1;
        double oldest, newest;
        for (int i = 0;; ++i) {
            for (int j = 0; j < count; ++j)
                images[j] = camera(sources[j]);
            const double now = monotonic();
            oldest = newest = images[0].stamp;
            bool valid = true;
            for (int j = 0; j < count; ++j) {
                const auto &img = images[j];
                valid &= img.jpeg && fresh(now, img.stamp, .15) && img.jpeg->size() <= 5000000;
                oldest = std::min(oldest, img.stamp);
                newest = std::max(newest, img.stamp);
            }
            if (valid && newest - oldest < n17_step_seconds)
                break;
            if (i >= 60)
                return failure(409, valid ? "camera_not_synchronized" : "camera_unavailable");
            std::this_thread::sleep_for(10ms);
        }
        for (int j = 0; j < count; ++j) {
            const auto &b = *images[j].jpeg;
            auto dims = jpeg_size(std::string_view(reinterpret_cast<const char *>(b.data()), b.size()));
            if (dims != std::make_pair(1920, 1080))
                return failure(409, "wrong_camera_format");
        }
        Json snapshot;
        double acquired = 0, sample_stamp = 0;
        {
            Lock guard(mu);
            double t = monotonic();
            auto st = ctrl.status(t);
            if (!st.at("ready").get<bool>())
                return failure(409, "feedback_unavailable");
            const Measurement *nearest = nullptr;
            double delta = n17_step_seconds;
            for (auto &item : history) {
                // Match a single 26-axis measurement to all exposures. The
                // most distant camera must also be within one model step.
                const double stamp = item.data.body.stamp;
                const auto error = std::max(std::abs(oldest - stamp), std::abs(newest - stamp));
                if (stamp >= n17_since && item.epoch == ctrl.epoch() && error < delta && item.data.hands_valid(t)) {
                    delta = error;
                    nearest = &item;
                }
            }
            if (!nearest)
                return failure(409, "sample_unavailable");
            auto &data = nearest->data;
            sample_stamp = data.body.stamp;
            snapshot = hands_for(data, t);
            snapshot["q"] = data.body.q;
            snapshot["runtime_id"] = st["runtime_id"];
            snapshot["epoch"] = nearest->epoch;
            snapshot["sample"] = nearest->sample;
            acquired = std::min({oldest, data.body.stamp, data.hand_stamp[0], data.hand_stamp[1]});
        }
        if (cfg.contains("calibrated_hand_ranges"))
            snapshot["calibrated_hand_ranges"] = cfg.at("calibrated_hand_ranges");
        const auto front = digest(*images[0].jpeg);
        std::string id = front, left, right;
        if (triple) {
            left = digest(*images[1].jpeg);
            right = digest(*images[2].jpeg);
            const auto hashes = front + left + right;
            id = digest(Bytes(hashes.begin(), hashes.end()));
        }
        Json obs = adapter->observe(snapshot, id, acquired);
        if (triple) {
            obs["profile"] = "checkpoint-12000";
            obs["front_image_id"] = front;
            obs["left_image_id"] = left;
            obs["right_image_id"] = right;
            obs["camera_spread_ms"] = (newest - oldest) * 1000.;
        }
        obs["simulation"] = device.simulation();
        obs["target_supported"] = cfg.value("n17_targets", false);
        obs["shadow_only"] = !cfg.value("n17_targets", false);
        {
            Lock guard(mu);
            if (ctrl.epoch() != obs.at("epoch"))
                return failure(409, "stale_epoch");
            if (sample_stamp < n17_since)
                return failure(409, "sample_unavailable");
            observations.push_back(obs);
            if (observations.size() > 32)
                observations.pop_front();
        }
        // Only the metadata above is retained in the locked observation cache.
        obs["jpeg_base64"] = base64(*images[0].jpeg);
        if (triple) {
            obs["left_jpeg_base64"] = base64(*images[1].jpeg);
            obs["right_jpeg_base64"] = base64(*images[2].jpeg);
        }
        return {200, std::move(obs)};
    }
    Reply predict(const Json &payload, bool target) {
        if (target && !cfg.value("n17_targets", false))
            return failure(403, "n17_shadow_only");
        Json obs, body = payload, seq = nullptr;
        if (!body.is_object())
            return failure(400, "invalid_fields");
        if (target) {
            if (!body.contains("seq"))
                return failure(400, "invalid_counter");
            seq = body["seq"];
            body.erase("seq");
        }
        {
            Lock guard(mu);
            ctrl.expire(monotonic());
            if (!body.contains("epoch") || !body["epoch"].is_number_integer() ||
                !(body["epoch"] > 0) || !(body["epoch"] <= 9007199254740991LL))
                return failure(400, "invalid_fields");
            if (body["epoch"] != ctrl.epoch())
                return failure(409, "stale_epoch");
            for (auto &saved : observations)
                if (saved["runtime_id"] == body.at("runtime_id") && saved["epoch"] == body["epoch"] &&
                    saved["image_id"] == body.at("image_id") && saved["sample"] == body.at("sample")) {
                    obs = saved;
                    break;
                }
        }
        if (obs.is_null())
            return failure(409, "unknown_observation");
        // Resolve the adapter from the saved observation, never from
        // request fields. Both shadow and execute use the same contract.
        const bool triple = obs.value("profile", "") == "checkpoint-12000";
        const auto &adapter = triple ? model12000 : model;
        if (!adapter)
            return failure(409, profile12000_error);
        auto report = adapter->assess(obs, body, monotonic());
        if (!target)
            return {200, std::move(report)};
        const double stamp = obs.at("acquired_monotonic");
        if (!fresh(monotonic(), stamp, n17_sample_ttl))
            return failure(409, "stale_sample");
        if (report.at("outside_action_percentiles") != 0)
            return failure(400, "out_of_distribution");
        if (report.at("first_arm_offset_exceeded") == true)
            return {409, {{"error", "target_too_far"}, {"step", 0},
                          {"selected_delta_rad", report.at("first_arm_delta_max_rad")},
                          {"selected_joint", report.at("first_arm_joint")}, {"limit_rad", n17_first_step_rad}}};
        // Validate the complete prediction outside the writer lock. The arbiter
        // consumes a single time-indexed plan, never a queue of individual requests.
        const auto &actions = body.at("actions");
        const auto chunk = adapter->decode(actions, body.at("format"));
        ModelPlan plan{};
        static_assert(std::tuple_size<ModelPlan>::value == std::tuple_size<N17::Chunk>::value);
        const bool with_hands = cfg.contains("calibrated_hand_ranges");
        for (size_t k = 0; k < plan.size(); ++k) {
            const auto &row = chunk[k];
            auto &point = plan[k];
            for (size_t i = 0; i < point.q.size(); ++i)
                point.q[i] = row[2 * (i % 7) + i / 7];
            if (with_hands)
                point.hands.emplace();
        }
        if (with_hands) {
            const auto &ranges = cfg.at("calibrated_hand_ranges");
            // Keep absolute inputs at wire precision. Rounding them before validation
            // could hide a real overshoot that maps to the same float as a limit.
            const bool absolute = body.at("format") == "absolute_rad";
            for (int i = 0; i < 12; i++) {
                // Only the original front-only head has constant ring/pinky
                // channels. The three-view checkpoint controls all 12 motors.
                if (!triple && i % 6 >= 4)
                    continue;
                const auto range = FingerRange::read(ranges, i);
                if (!range)
                    return failure(409, "invalid_calibration");
                for (size_t k = 0; k < plan.size(); ++k) {
                    const double rad = absolute ? actions.at(k).at(14 + i).get<double>() : chunk[k][14 + i];
                    const auto target_q = range->normalized(rad);
                    if (!target_q)
                        return failure(400, "invalid_finger");
                    plan[k].hands->at(i / 6)[i % 6] = *target_q;
                }
            }
        }
        Lock guard(mu);
        const double t = monotonic();
        std::optional<Hands> measured;
        if (with_hands) {
            if (!latest || !latest->hands_valid(t))
                return failure(409, "hand_feedback_expired");
            measured = latest->fingers;
            // Untrained channels hold their measured positions throughout the plan.
            if (!triple)
                for (auto &point : plan)
                    for (size_t side = 0; side < 2; ++side)
                        for (size_t j : {4u, 5u})
                            (*point.hands)[side][j] = (*measured)[side][j];
        }
        Json ids{{"epoch", body.at("epoch")}, {"sample", body.at("sample")}, {"seq", seq}};
        if (triple)
            ids["profile"] = "checkpoint-12000";
        auto reply = ctrl.model_plan(ids, stamp, plan, measured, t);
        // Elapsing the prediction horizon is a dropped frame, not a
        // process failure. No stale target is installed and no lease renewed.
        if (reply.first == 409 && reply.second.value("error", "") == "horizon_elapsed" &&
            body.at("epoch") == ctrl.epoch())
            return {200, {{"accepted", false}, {"skipped", true}, {"reason", "horizon_elapsed"},
                          {"epoch", ctrl.epoch()}, {"sample", body.at("sample")},
                          {"age_ms", (t - stamp) * 1000.}, {"seq", seq}}};
        if (reply.first != 200)
            return reply;
        return {200,
                {{"accepted", true},
                 {"age_ms", (t - stamp) * 1000.},
                 {"epoch", ctrl.epoch()},
                 {"sample", body.at("sample")},
                 {"step", reply.second.at("step")},
                 {"hands", with_hands},
                 {"seq", seq}}};
    }
    Reply api(const std::string &role, const std::string &action, const Json &b) {
        // The v1 streaming endpoint may opt into an existing manual session.
        // Never route an unscoped legacy target into another owner's writer.
        if (action == "target" && (b.contains("client") || b.contains("runtime_id")))
            return api(role, "manual_target", b);
        if (action.compare(0, 7, "manual_") == 0) {
            if (role != "api")
                return failure(403, "forbidden");
            const bool need_start = action == "manual_pose" && b.contains("preset") &&
                                    b.at("preset") == "checkpoint-12000";
            if (need_start && !start12000)
                return failure(409, model12000 ? "invalid_calibration" : profile12000_error);
            Lock guard(mu);
            const double now = monotonic();
            const bool was_started = ctrl.started();
            if (ctrl.restarting() && action != "manual_stop" && action != "manual_estop" && action != "manual_status")
                return failure(409, "restart_pending");
            if (action == "manual_deepseek" && (!running || planning || maintenance))
                return failure(409, "controller_busy");
            if (action == "manual_mode" || action == "manual_retake") {
                if (!running || maintenance)
                    return failure(409, "controller_busy");
                const auto rec = recorder.status();
                if (pending_home || convert_pending || rec.at("recording") == true || rec.at("flushing") == true)
                    return failure(409, "recording_busy");
            }
            auto result = ctrl.manual(action, b, now, device, latest ? &*latest : nullptr, start12000);
            if (action == "manual_status" && result.first == 200 && result.second.at("can_takeover_vision") == true) {
                const auto rec = recorder.status();
                if (!running || maintenance || pending_home || convert_pending ||
                    rec.at("recording") == true || rec.at("flushing") == true)
                    result.second["can_takeover_vision"] = false;
            }
            if (result.first == 200 && action == "manual_deepseek") {
                request = Request{ctrl.epoch(), b.at("sample").get<Id>(), b.at("instruction").get<std::string>(),
                                  b.at("max_travel_m").get<double>()};
                planning = true;
                plan_ready.notify_one();
            }
            if (result.first == 200 && action == "manual_vla") {
                // The mobility lease's epoch survives VLA stop/start. Pin
                // the next observation to a post-handoff joint sample.
                n17_since = now;
                observations.clear();
            }
            if (result.first == 200 && action == "manual_estop")
                save_stop(now, "manual");
            if (!was_started && ctrl.started() && latest)
                activation_pose = latest->body.joints;
            return result;
        }
        const bool record = action.compare(0, 7, "record_") == 0;
        if (record) {
            if (role != "mac")
                return failure(403, "forbidden");
            // Never block the motor, status or priority stop on archive reads.
            if (action == "record_list")
                return recordings.list(b);
            if (action == "record_read")
                return recordings.read(b);
            if (action != "record_start" && action != "record_stop" && action != "record_live")
                return failure(404, "not_found");
            if (!b.is_object() || b.size() != 1 || !b.contains("runtime_id") ||
                !b.at("runtime_id").is_number_integer())
                return failure(400, "invalid_fields");
        }
        if (action.compare(0, 4, "n17_") == 0) {
            if (role != "api")
                return failure(403, "forbidden");
            if (!model)
                return failure(404, "n17_disabled");
            try {
                if (action == "n17_observation" || action == "n17_observation12000")
                    return observation(action == "n17_observation12000");
                if (action == "n17_prediction" || action == "n17_target")
                    return predict(b, action == "n17_target");
            } catch (const Json::exception &) {
                return failure(400, "invalid_fields");
            } catch (const std::invalid_argument &) {
                return failure(400, "invalid_prediction");
            } catch (const std::exception &) {
                // Index, encoding or camera failures must not surface as a bare 500.
                return failure(500, "internal_error");
            }
            return failure(404, "not_found");
        }
        Reply r;
        {
            Lock guard(mu);
            double now = monotonic();
            if (action == "resume" && (role != "mac" || !may_resume()))
                return failure(role != "mac" ? 403 : 409, "resume_unavailable");
            if (action == "service_restart") {
                if (role != "mac")
                    return failure(403, "forbidden");
                r = restart_request(b, false, now);
            } else if (record) {
                auto state = ctrl.status(now);
                if (state.at("runtime_id") != b.at("runtime_id"))
                    return failure(409, "stale_runtime");
                if (action == "record_live") {
                    // Select the rolling window at receipt, independent of
                    // manual recording, motion ownership and emergency latches.
                    if (!running || maintenance || ctrl.restarting() || !recorder.save_live(now))
                        return failure(409, "live_unavailable");
                } else if (!set_recording(action == "record_start", "mac"))
                    return failure(409, "recorder_busy");
                r = {200, std::move(state)};
            } else if (action == "move" && b.contains("preset")) {
                if (role != "api")
                    return failure(403, "forbidden");
                std::optional<Hands> measured;
                if (latest && latest->hands_valid(now))
                    measured = latest->fingers;
                r = ctrl.preset(b, measured, now);
            } else {
                r = ctrl.handle(role, action, b, now);
            }
            if (r.first != 200)
                return r;
            if (role == "mac" && action == "stop")
                save_stop(now, "mac");
            if (action == "resume" && !finish_resume(now))
                return failure(409, "review_clear_failed");
            if (r.second.at("can_resume") == true)
                r.second["can_resume"] = may_resume();
            if (action == "reset")
                saved_stop = false;
            if (maintenance && action == "reset") {
                try {
                    storage.clear_lock();
                    maintenance = false;
                } catch (...) {
                    ctrl.fault("review_clear_failed", monotonic());
                    return failure(409, "review_clear_failed");
                }
            }
            if (role == "mac")
                r.second["service_restart_ms"] = restart_ticket(now);
            if (role == "mac" && latest)
                r.second.update(hands_for(*latest, now));
        }
        if (role == "mac") {
            auto info = recorder.status();
            info["capture_errors"] = capture_errors.load();
            info["converting"] = convert_pending.load();
            r.second["recorder"] = std::move(info);
            r.second.update(power.snapshot());
            auto dir = cfg.value("tactile_dir", "");
            if (!dir.empty())
                r.second.update(tactile(dir, int64_t(monotonic() * 1e9)));
        }
        return r;
    }
    bool replace_tracking(bool forced) {
        // Serialize admission and pose invalidation with every control command.
        // Even a paused headset keeps its manual mode alive through this socket.
        Lock guard(mu);
        const bool driving = ctrl.tracking_authority();
        if (driving && !forced) {
            ++tracking_busy_rejections;
            return false;
        }
        ++tracking_replacements;
        const auto now = monotonic();
        ctrl.replace_tracking(now);
        if (driving) {
            ++tracking_replacement_stops;
            save_stop(now, "vision");
        }
        hands = head = nullptr;
        hand_t = head_t = -INFINITY;
        return true;
    }
    Routes routes() {
        Routes r;
        r.event = [this](Json e) { event(std::move(e)); };
        r.try_replace_tracking = [this] { return replace_tracking(false); };
        r.replace_tracking = [this] { replace_tracking(true); };
        r.frame = camera;
        r.command = [this](const std::string &cmd) { return command(cmd); };
        r.heartbeat = [this] {
            Lock guard(mu);
            auto t = monotonic();
            const auto state = ctrl.status(t, latest ? &*latest : nullptr);
            Json hb = vision_state(state, indicators(t)).at("hb");
            // Joint snapshots stay on PC2's local diagnostic channel, outside /state.
            hb["FIRST_WRITE_FAULT"] = first_write_fault;
            hb["LAST_RETURN_INTERRUPTION"] = state.at("last_return_interruption");
            hb["RETURN_HEAD_FRAMES"] = state.at("return_head_frames");
            hb["VISION_HAND_SKIPS"] = context.value("vision_hand_skips", 0u);
            hb["API_HAND_SKIPS"] = context.value("api_hand_skips", 0u);
            hb["LATE_IK_SKIPS"] = context.value("late_ik_skips", 0u);
            hb["WRITE_SKIPS"] = context.value("write_skips", 0u);
            hb["FALLBACK_WRITES"] = context.value("fallback_writes", 0u);
            hb["EXPIRED_SKIPS"] = context.value("expired_skips", 0u);
            hb["LATE_WRITES"] = context.value("late_writes", 0u);
            hb["LAST_SKIP"] = context.value("last_skip", "");
            return hb;
        };
        r.launcher = [this](const std::string &method, const std::string &url, const std::string &source,
                            const Json &headers) {
            Json c, status;
            {
                Lock guard(mu);
                auto t = monotonic();
                status = ctrl.status(t, latest ? &*latest : nullptr);
                c = indicators(t);
            }
            return vision_route(
                method, url, source, headers, status, c,
                [this, &url](auto &cmd) { return command(cmd, url); }, [this](auto &v) { power.record(v); });
        };
        return r;
    }
};
Runtime::Runtime(const Json &cfg, Device &d, CameraSource f, Storage &key, bool managed, Planner plan)
    : s(std::make_unique<State>(cfg, d, std::move(f), key, managed, plan)) {}
Runtime::~Runtime() = default;
void Runtime::start() { s->start(); }
void Runtime::stop() { s->stop(); }
void Runtime::image(const std::string &name, const Image &image) {
    if (!s->running)
        return;
    try {
        s->recorder.image(name, image);
    } catch (...) {
        ++s->capture_errors;
    }
}
bool Runtime::restart_requested() { return s->reboot_service; }
Routes Runtime::routes() { return s->routes(); }
Reply Runtime::api(const std::string &role, const std::string &a, const Json &b) {
    return s->api(role, a, b);
}
} // namespace g1
