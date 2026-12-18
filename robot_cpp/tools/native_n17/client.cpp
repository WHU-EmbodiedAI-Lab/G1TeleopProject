// One inference process, one backend. Only explicit --execute can submit targets.
#include "engine.hpp"
#include "front_rectifier.hpp"
#include "rgb.hpp"
#include "g1/control.hpp"
#include "g1/n17.hpp"
#include <curl/curl.h>
#include <openssl/evp.h>
#include <openssl/sha.h>
#include <algorithm>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <memory>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>

namespace {
using J = nlohmann::json;
using std::string;
bool symbol(const string &s) {
    return !s.empty() && s.size() <= 64 &&
           s.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_") == string::npos;
}
struct Rejected : std::runtime_error {
    J fields = J::object();
    Rejected(const J &body, const string &fallback)
        : std::runtime_error(body.contains("error") && body.at("error").is_string() &&
                                     symbol(body.at("error").get_ref<const string &>())
                                 ? body.at("error").get<string>()
                                 : fallback) {
        fields["error"] = what();
        // Only propagate the diagnostic fields. Never echo arbitrary HTTP content.
        for (auto name : {"step", "selected_delta_rad", "limit_rad"})
            if (body.contains(name) && body.at(name).is_number())
                fields[name] = body.at(name);
        if (body.contains("selected_joint") && body.at("selected_joint").is_string() &&
            symbol(body.at("selected_joint").get_ref<const string &>()))
            fields["selected_joint"] = body.at("selected_joint");
    }
};
g1::Id counter(const J &body, const char *key) {
    const auto &v = body.at(key);
    if (!v.is_number_integer() || v <= 0 || v > g1::max_id)
        throw std::runtime_error("invalid_counter");
    return v.get<g1::Id>();
}
void require(bool test, const char *reason) {
    if (!test)
        throw std::runtime_error(reason);
}
string read_token(const string &path) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    struct stat st{};
    char bytes[132];
    bool ok = fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
              st.st_nlink == 1 && ((st.st_mode & 07777) == 0600 || (st.st_mode & 07777) == 0400) &&
              st.st_size >= 32 && st.st_size <= 131 && read(fd, bytes, sizeof(bytes)) == st.st_size;
    if (fd >= 0)
        close(fd);
    require(ok, "Invalid private token file");
    string token(bytes, st.st_size);
    if (token.back() == '\n')
        token.pop_back();
    require(token.size() >= 32 &&
                token.find_first_not_of(
                    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~+/-=") == string::npos,
            "Invalid token");
    return token;
}
size_t append(char *p, size_t size, size_t count, void *dest) {
    auto &out = *static_cast<string *>(dest);
    if (!size || count > (8 * 1024 * 1024 - out.size()) / size)
        return 0;
    out.append(p, size * count);
    return size * count;
}
J request_json(int port, const string &token, const string &route, const string &body = {}) {
    const auto url = "http://127.0.0.1:" + std::to_string(port) + "/v2/n17/" + route;
    std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> c(curl_easy_init(), curl_easy_cleanup);
    require(bool(c), "curl_init");
    curl_slist *list = curl_slist_append(nullptr, ("Authorization: Bearer " + token).c_str());
    list = curl_slist_append(list, "Content-Type: application/json");
    list = curl_slist_append(list, "Expect:");
    std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> headers(list, curl_slist_free_all);
    string output;
    auto curl = c.get();
    curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl, CURLOPT_PROXY, "");
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers.get());
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 10L);
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, append);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &output);
    if (!body.empty())
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body.c_str());
    require(curl_easy_perform(curl) == CURLE_OK, "request_failed");
    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    auto response = J::parse(output, nullptr, false);
    if (status != 200)
        throw Rejected(response, "http_" + std::to_string(status));
    require(response.is_object(), "invalid_response");
    return response;
}
string sha256(const void *data, size_t size) {
    unsigned char hash[SHA256_DIGEST_LENGTH];
    require(SHA256(static_cast<const unsigned char *>(data), size, hash) != nullptr, "hash_failed");
    string digest;
    for (auto b : hash) {
        constexpr char hex[] = "0123456789abcdef";
        digest += hex[b >> 4];
        digest += hex[b & 15];
    }
    return digest;
}

// Read the original bytes once. A re-serialized JSON document has a different
// SHA-256 and could silently pair a new optical model with an old mount.
string calibration_file(const std::filesystem::path &path, const char *error) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
        throw std::runtime_error(error);
    struct stat st{};
    bool valid = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= 1024 * 1024;
    string bytes(valid ? size_t(st.st_size) : 0, '\0');
    char extra;
    valid = valid && read(fd, bytes.data(), bytes.size()) == st.st_size && read(fd, &extra, 1) == 0;
    close(fd);
    require(valid, error);
    return bytes;
}

struct Camera {
    std::unique_ptr<retina::FrontRectifier> map;
    J info;

    void load(const std::filesystem::path &dir, const string &expected = {}) {
        const char *error = "invalid_camera_intrinsics";
        try {
            const auto raw = calibration_file(dir / "front-1920x1080.json", error);
            const auto intr = J::parse(raw);
            const auto size = J::array({1920, 1080});
            require(intr.at("camera") == "front" && intr.at("port") == "3.4" &&
                        intr.at("model") == "fisheye" && intr.at("image_size") == size &&
                        intr.at("rectified_preview").at("model") == "pinhole" &&
                        intr.at("rectified_preview").at("image_size") == size, error);
            error = "invalid_camera_extrinsics";
            const auto mount = calibration_file(dir / "handeye-extrinsics.json", error);
            const auto ext = J::parse(mount);
            const auto &front = ext.at("mounts").at("front");
            require(ext.at("schema") == "g1-usb-handeye-v1" && ext.at("image_size") == size &&
                        front.at("port") == "3.4" && front.at("parent") == "torso_link" &&
                        front.at("optical_frame") == "front_usb_optical" &&
                        front.at("intrinsics_file") == "front-1920x1080.json", error);
            const auto digest = sha256(raw.data(), raw.size());
            const auto pair = digest + sha256(mount.data(), mount.size());
            const auto id = sha256(pair.data(), pair.size()).substr(0, 16);
            require(front.at("intrinsics_sha256") == digest && (expected.empty() || expected == id),
                    "camera_pair_mismatch");
            error = "invalid_camera_calibration";
            map = std::make_unique<retina::FrontRectifier>(intr, ext);
            const auto &k = intr.at("K");
            info = {{"valid", true}, {"id", id}, {"fx", k[0][0]}, {"fy", k[1][1]},
                    {"cx", k[0][2]}, {"cy", k[1][2]},
                    {"rectified_fx", intr.at("rectified_preview").at("K")[0][0]},
                    {"origin_m", map->origin()}, {"center_ray_torso", map->ray(959.5, 539.5)},
                    {"motion_validated", ext.value("motion_validated", false)}};
        } catch (const J::exception &) {
            throw std::runtime_error(error);
        }
    }

    // Diagnostic metadata is local. Keep the raw observation's image_id on the wire.
    void describe(J &result, const retina::Bytes &rgb, bool first) const {
        if (map) {
            result["camera_id"] = info.at("id");
            result["camera_view"] = "front_rectified";
            if (first)
                result["model_rgb_sha256"] = sha256(rgb.data(), rgb.size());
        }
    }
};

retina::Bytes jpeg(const J &obs) {
    const auto &text = obs.at("jpeg_base64").get_ref<const string &>();
    require(text.size() >= 4 && text.size() % 4 == 0, "Invalid JPEG encoding");
    retina::Bytes bytes(text.size() / 4 * 3);
    int n =
        EVP_DecodeBlock(bytes.data(), reinterpret_cast<const unsigned char *>(text.data()), int(text.size()));
    require(n > 2, "Invalid base64");
    bytes.resize(n - (text.back() == '=') - (text[text.size() - 2] == '='));
    require(sha256(bytes.data(), bytes.size()) == obs.at("image_id"), "Frame hash mismatch");
    return bytes;
}
#ifdef G1_WITH_TENSORRT
constexpr char backend[] = "tensorrt";
constexpr char artifact[] = "/stage_c.plan";
#else
constexpr char backend[] = "libtorch";
constexpr char artifact[] = "/stage_c.pt";
#endif

template <typename Integer> Integer count_arg(const string &value, Integer maximum) {
    Integer n = 0;
    const char *end = value.data() + value.size();
    auto r = std::from_chars(value.data(), end, n);
    require(r.ec == std::errc() && r.ptr == end && n > 0 && n <= maximum, "Invalid numeric argument");
    return n;
}

double count_double(const string &value) {
    char *end = nullptr;
    double d = std::strtod(value.c_str(), &end);
    require(end == value.c_str() + value.size() && std::isfinite(d) && d >= 0 && d <= 3600,
            "Invalid numeric argument");
    return d;
}

// Deterministic test inputs. Benchmark mode never reads a token or opens a socket.
J benchmark(StageC &engine, const g1::N17 &adapter, const J &manifest, int runs) {
    std::vector<unsigned char> rgb(256 * 256 * 3);
    for (size_t i = 0; i < rgb.size(); ++i)
        rgb[i] = static_cast<unsigned char>((i * 37 + 13) % 256);
    StageC::State state;
    for (size_t i = 0; i < state.size(); ++i)
        state[i] = (int(i) - 13) / 16.f;
    std::vector<double> samples;
    double first = 0, peak = 0;
    const bool reference = manifest.contains("synthetic_actions");
    auto expected =
        reference ? adapter.decode(manifest.at("synthetic_actions"), "normalized") : g1::N17::Chunk{};
    for (int i = 0; i <= runs; ++i) {
        auto t = std::chrono::steady_clock::now();
        auto out = engine.infer(rgb, state);
        auto ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t).count();
        if (!i)
            first = ms;
        else
            samples.push_back(ms);
        auto action = adapter.decode(out, "normalized");
        if (reference)
            for (size_t j = 0; j < action.size(); ++j)
                for (size_t k = 0; k < 26; ++k)
                    peak = std::max(peak, std::abs(double(action[j][k]) - expected[j][k]));
    }
    std::sort(samples.begin(), samples.end());
    return {{"mode", "offline"},
            {"backend", backend},
            {"device", manifest.at("device")},
            {"side", manifest.at("side")},
            {"iterations", runs},
            {"first_ms", first},
            {"p50_ms", samples[(runs - 1) / 2]},
            {"p95_ms", samples[(95 * runs - 1) / 100]},
            {"synthetic_max_abs_error_rad", reference ? J(peak) : J(nullptr)}};
}

using TimingClock = std::chrono::steady_clock;
double elapsed_ms(TimingClock::time_point from, TimingClock::time_point to) {
    return std::chrono::duration<double, std::milli>(to - from).count();
}
// A cycle starts before fetching the synchronized observation. Server
// acquisition age can be larger and uses the PC2 monotonic clock only.
struct CycleTimes {
    TimingClock::time_point begin = TimingClock::now(), fetched{}, inferred{};
    void finish(J &line) const {
        auto end = TimingClock::now();
        line["cycle_ms"] = elapsed_ms(begin, end);
        if (fetched != TimingClock::time_point{})
            line["fetch_ms"] = elapsed_ms(begin, fetched);
        if (inferred != TimingClock::time_point{})
            line["response_ms"] = elapsed_ms(inferred, end);
    }
};

// Only the first target may claim control. Elapsed predictions are skipped.
// Continue with a new observation from the same instance and epoch. Never resend a target or reacquire after losing the epoch.
int execute_loop(int port, const string &token, StageC &engine, const g1::N17 &adapter, const J &manifest,
                 const J &profile, int samples, double interval, g1::Id runtime, g1::Id epoch,
                 const Camera &camera) {
    int64_t seq = 0;
    bool established = false, missed = false;
    g1::Id last_sample = 0;
    for (int attempt = 0; attempt < samples; ++attempt) {
        J result{{"mode", "execute"},
                 {"backend", backend},
                 {"device", manifest.at("device")},
                 {"side", manifest.at("side")},
                 {"accepted", false},
                 {"error", nullptr}};
        CycleTimes timer;
        const char *failure = "invalid_observation";
        try {
            J obs;
            // A handoff invalidates the old epoch's image/state pair. Wait
            // briefly for a newly synchronized pair, never retry a command.
            for (int read = 0;; ++read) {
                try {
                    obs = request_json(port, token, "observation");
                    break;
                } catch (const Rejected &e) {
                    if (read >= 5 || e.fields.at("error") != "sample_unavailable")
                        throw;
                    std::this_thread::sleep_for(std::chrono::milliseconds(20));
                }
            }
            timer.fetched = TimingClock::now();
            const auto observed_runtime = counter(obs, "runtime_id");
            const auto observed_epoch = counter(obs, "epoch");
            const auto observed_sample = counter(obs, "sample");
            require(!runtime || observed_runtime == runtime, "stale_runtime");
            require(!missed || observed_sample > last_sample, "stale_sample");
            last_sample = observed_sample;
            require(!epoch || observed_epoch == epoch, "stale_epoch");
            require(obs.at("simulation") == false && obs.at("shadow_only") == false &&
                        obs.at("target_supported") == true,
                    "targets_unavailable");
            require(obs.at("schema") == manifest.at("profile") &&
                        obs.at("joint_names") == profile.at("joint_names") &&
                        obs.at("normalized_state").is_array() && obs.at("normalized_state").size() == 26 &&
                        obs.at("state_rad").is_array() && obs.at("state_rad").size() == 26 &&
                        obs.at("valid_steps") == 16 && obs.at("padded_steps") == 40 && obs.at("step_ms") == 50,
                    "profile_mismatch");
            for (const auto &coordinate : obs.at("normalized_state"))
                require(coordinate.is_number(), "Expected a numeric normalized state");
            auto rgb = retina::prepare(jpeg(obs), camera.map.get());
            camera.describe(result, rgb, attempt == 0);
            auto state = obs.at("normalized_state").get<StageC::State>();
            for (float x : state)
                require(x >= -1 && x <= 1, "Invalid normalized state");
            failure = "inference_failed";
            auto start = std::chrono::steady_clock::now();
            auto output = engine.infer(rgb, state);
            auto ms =
                std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
            timer.inferred = TimingClock::now();
            result["model_ms"] = ms;
            result["prepare_ms"] = elapsed_ms(timer.fetched, start);
            auto decoded = adapter.decode(output, "normalized");
            // Report the model's own first arm step for the console log.
            double first_step = 0;
            size_t first_joint = 0;
            const auto &measured = obs.at("state_rad");
            for (size_t j = 0; j < 14; ++j) {
                double delta = std::abs(double(decoded[0][j]) - measured.at(j).get<double>());
                if (delta > first_step) {
                    first_step = delta;
                    first_joint = j;
                }
            }
            if (first_step > g1::n17_first_step_rad) {
                result["step"] = 0;
                result["selected_joint"] = profile.at("joint_names").at(first_joint);
                result["selected_delta_rad"] = double(decoded[0][first_joint]) - measured.at(first_joint).get<double>();
                result["limit_rad"] = g1::n17_first_step_rad;
            }
            result["first_step_rad"] = first_step;
            result["first_step_limit_rad"] = g1::n17_first_step_rad;
            failure = "invalid_ack";
            J payload{{"actions", std::move(decoded)}, {"format", "absolute_rad"},
                      {"seq", ++seq}};
            for (auto name : {"runtime_id", "epoch", "sample", "image_id", "schema"})
                payload[name] = obs.at(name);
            J accepted;
            try {
                accepted = request_json(port, token, "target", payload.dump());
            } catch (const Rejected &e) {
                // Compatibility with PC2 releases that report the end of
                // the prediction horizon as an HTTP conflict.
                if (e.fields.at("error") != "horizon_elapsed")
                    throw;
                accepted = {{"accepted", false}, {"skipped", true}, {"reason", "horizon_elapsed"}};
            }
            if (accepted.contains("age_ms") && accepted.at("age_ms").is_number())
                result["age_ms"] = accepted.at("age_ms");
            if (accepted.at("accepted") == false && accepted.value("skipped", false) &&
                accepted.value("reason", "") == "horizon_elapsed") {
                runtime = observed_runtime;
                epoch = observed_epoch;
                missed = true;
                result.erase("accepted");
                result.erase("error");
                result["event"] = "expired_prediction_discarded";
                result["seq"] = seq;
                timer.finish(result);
                std::cout << result.dump(-1) << std::endl;
                continue;
            }
            if (accepted.at("accepted") != true)
                throw Rejected(accepted, "target_rejected");
            const auto granted = counter(accepted, "epoch");
            // The stop-only arbiter increments the epoch on the first handoff
            // from vision. An existing API lease keeps its epoch.
            require(granted == observed_epoch || (!established && granted == observed_epoch % g1::max_id + 1),
                    "stale_epoch");
            require(!accepted.contains("runtime_id") || counter(accepted, "runtime_id") == observed_runtime,
                    "stale_runtime");
            require(counter(accepted, "sample") == observed_sample && counter(accepted, "seq") == g1::Id(seq) &&
                        accepted.at("step").is_number_integer() && accepted.at("step") >= 0 &&
                        accepted.at("step") < 16 && accepted.at("hands").is_boolean(),
                    "invalid_ack");
            runtime = observed_runtime;
            epoch = granted;
            established = true;
            missed = false;
            result.update({{"accepted", true},
                           {"epoch", accepted.at("epoch")},
                           {"step", accepted.at("step")},
                           {"hands", accepted.at("hands")},
                           {"seq", accepted.at("seq")},
                           {"model_ms", ms}});
            timer.finish(result);
            std::cout << result.dump(-1) << std::endl;
            if (interval > 0)
                std::this_thread::sleep_for(std::chrono::duration<double>(interval));
            continue;
        } catch (const Rejected &e) {
            result.update(e.fields);
        } catch (const std::exception &e) {
            result["error"] = symbol(e.what()) ? e.what() : failure;
        }
        timer.finish(result);
        std::cout << result.dump(-1) << std::endl;
        return 1;
    }
    return 0;
}

} // namespace
int main(int argc, char **argv) try {
    Camera camera;
    if (argc >= 2 && string(argv[1]) == "--check-camera") {
        try {
            require(argc == 3 && *argv[2], "invalid_camera_calibration");
            camera.load(argv[2]);
            std::cout << camera.info.dump() << '\n';
            return 0;
        } catch (const std::exception &e) {
            const string error = symbol(e.what()) ? e.what() : "invalid_camera_calibration";
            std::cout << J{{"valid", false}, {"error", error}}.dump() << '\n';
            return 1;
        }
    }
    string camera_dir, camera_id;
    string folder, key, stats = "config/n17_stats.json";
    int port = 0, runs = 0, samples = 1;
    bool live = false, execute = false;
    g1::Id expected_runtime = 0, expected_epoch = 0;
    double interval = 0;
    for (int i = 1; i < argc; ++i) {
        string arg = argv[i];
        if (arg == "--allow-live-read-only") {
            live = true;
            continue;
        }
        if (arg == "--execute") {
            execute = true;
            continue;
        }
        require(++i < argc, "Missing argument");
        if (arg == "--model")
            folder = argv[i];
        else if (arg == "--camera-calibration" || arg == "--camera-id") {
            auto &value = arg == "--camera-calibration" ? camera_dir : camera_id;
            require(value.empty() && *argv[i], "invalid_camera_calibration");
            value = argv[i];
        } else if (arg == "--token-file")
            key = argv[i];
        else if (arg == "--stats")
            stats = argv[i];
        else if (arg == "--port")
            port = count_arg(argv[i], 65535);
        else if (arg == "--benchmark")
            runs = count_arg(argv[i], 10000);
        else if (arg == "--samples")
            samples = count_arg(argv[i], 1000000000); // long-running execute loops
        else if (arg == "--interval")
            interval = count_double(argv[i]);
        else if (arg == "--expected-runtime" || arg == "--expected-epoch") {
            auto &id = arg == "--expected-runtime" ? expected_runtime : expected_epoch;
            require(!id, "duplicate_expectation");
            id = count_arg(argv[i], g1::max_id);
        } else
            throw std::runtime_error("Unknown option");
    }
    // The console sampled both before launching. Bind the first post-warmup
    // observation to that exact session, even if model loading took seconds.
    require((!expected_runtime && !expected_epoch) || (execute && expected_runtime && expected_epoch),
            "invalid_expectation");
    require(!folder.empty() &&
                (runs ? (port == 0 && key.empty() && !live && !execute && samples == 1)
                      : (port > 0 && !key.empty() && !(live && execute))),
            "Use --model DIR [--stats FILE] with --benchmark N, or --port N --token-file FILE "
            "[--camera-calibration DIR [--camera-id ID]] [--samples N] "
            "[--execute [--interval S] [--expected-runtime ID --expected-epoch ID]]");
    require((!camera_dir.empty() || camera_id.empty()) && (!runs || camera_dir.empty()),
            "invalid_camera_calibration");
    if (!camera_dir.empty())
        camera.load(camera_dir, camera_id);
    auto manifest = J::parse(std::ifstream(folder + "/manifest.json"));
    auto profile = J::parse(std::ifstream(stats));
    require(manifest.at("profile") == "g1.brainco.stage_c.v1" &&
                (manifest.at("side") == "left" || manifest.at("side") == "right"),
            "Unexpected model");
    require(manifest.value("backend", "libtorch") == backend,
            "Model manifest does not match the compiled backend");
    g1::N17 adapter(stats);
    auto token = runs ? string{} : read_token(key);
    auto load_started = TimingClock::now();
    StageC engine(folder + artifact, manifest.at("device").get<string>());
    auto loaded = TimingClock::now();
    if (runs) {
        std::cout << benchmark(engine, adapter, manifest, runs).dump(2) << '\n';
        return 0;
    }
#ifdef G1_WITH_TENSORRT
    // Driver initialization and the first enqueue must not age the live observation.
    std::vector<unsigned char> warm(256 * 256 * 3, 0);
    engine.infer(warm, {});
#else
    // MPS compiles its kernels on the first run and can take several seconds.
    // Warm up before requesting the first live observation.
    {
        std::vector<unsigned char> warm(256 * 256 * 3, 0);
        // TorchScript may specialize the graph after the profiling pass.
        // Keep that latency outside the first real observation's horizon.
        engine.infer(warm, {});
        engine.infer(warm, {});
    }
#endif
    auto warmed = TimingClock::now();
    require(!curl_global_init(CURL_GLOBAL_DEFAULT), "curl_global_init");
    if (execute) {
        const int code = execute_loop(port, token, engine, adapter, manifest, profile, samples, interval,
                                      expected_runtime, expected_epoch, camera);
        curl_global_cleanup();
        return code;
    }
    for (int sample = 0; sample < samples; ++sample) {
        CycleTimes timer;
        auto obs = request_json(port, token, "observation");
        timer.fetched = TimingClock::now();
        // A live server may also offer targets. This path calls only the
        // non-executing prediction route, with no execution sequence number.
        require(obs.at("shadow_only") == true ||
                    (live && obs.at("simulation") == false && obs.at("target_supported") == true),
                "Expected shadow endpoint");
        require(obs.at("simulation") == true || (live && obs.at("simulation") == false),
                "Source is not a fixture");
        require(obs.at("schema") == manifest.at("profile") &&
                    obs.at("joint_names") == profile.at("joint_names") &&
                    obs.at("normalized_state").is_array() && obs.at("normalized_state").size() == 26 &&
                    obs.at("valid_steps") == 16 && obs.at("padded_steps") == 40 && obs.at("step_ms") == 50,
                "Observation profile mismatch");
        for (const auto &coordinate : obs.at("normalized_state"))
            require(coordinate.is_number(), "Expected a numeric normalized state");
        auto rgb = retina::prepare(jpeg(obs), camera.map.get());
        J result = J::object();
        camera.describe(result, rgb, sample == 0);
        auto state = obs.at("normalized_state").get<StageC::State>();
        for (float x : state)
            require(x >= -1 && x <= 1, "Invalid normalized state");
        auto start = std::chrono::steady_clock::now();
        auto output = engine.infer(rgb, state);
        auto ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
        timer.inferred = TimingClock::now();
        J request{{"actions", adapter.decode(output, "normalized")}, {"format", "absolute_rad"}};
        auto keys = {"runtime_id", "epoch", "sample", "image_id", "schema"};
        for (auto name : keys)
            request[name] = obs.at(name);
        auto report = request_json(port, token, "prediction", request.dump());
        timer.finish(result);
        result["prepare_ms"] = elapsed_ms(timer.fetched, start);
        result["sample"] = obs.at("sample");
        if (sample == 0) {
            result["load_ms"] = elapsed_ms(load_started, loaded);
            result["warm_ms"] = elapsed_ms(loaded, warmed);
        }
        require(report.at("shadow_only") == true, "Expected shadow endpoint");
        for (auto name : keys)
            require(obs.at(name) == report.at(name), "Unrelated assessment");
        require(report.at("executed") == false, "Expected non-executing assessment");
        result.update({{"mode", "shadow"},
                       {"backend", backend},
                       {"device", manifest.at("device")},
                       {"side", manifest.at("side")},
                       {"executed", false},
                       {"simulation", obs.at("simulation")},
                       {"model_ms", ms}});
        for (auto k :
             {"age_ms", "stale_sample", "target_expired", "horizon_elapsed", "first_arm_delta_max_rad"})
            result[k] = report.at(k);
        if (live) {
            for (auto key : {"first_arm_error", "peak_arm_delta_rad", "outside_action_percentiles"})
                result[key] = report.at(key);
            for (int j = 0; j < 14; ++j) {
                double measured = obs.at("state_rad").at(j);
                const auto &actions = request.at("actions");
                double peak = 0;
                for (const auto &row : actions)
                    peak = std::max(peak, std::abs(row.at(j).get<double>() - measured));
                result["state_arm"].push_back(measured);
                result["first_arm"].push_back(actions.front().at(j));
                result["last_arm"].push_back(actions.back().at(j));
                result["max_by_joint"].push_back(peak);
            }
        }
        std::cout << result.dump(samples == 1 ? 2 : -1) << std::endl;
    }
    curl_global_cleanup();
    return 0;
} catch (const std::exception &e) {
    if (std::find(argv + 1, argv + argc, string("--execute")) != argv + argc) {
        string msg = e.what();
        string error = symbol(msg) ? msg : "initialization_failed";
        if (msg == "Cannot open the TensorRT plan")
            error = "tensorrt_plan_unavailable";
        if (msg == "Invalid private token file" || msg == "Invalid token")
            error = "invalid_token";
        std::cout << J{{"mode", "execute"}, {"backend", backend}, {"accepted", false}, {"error", error}}.dump()
                  << std::endl;
        return 1;
    }
    std::cerr << "Stage C shadow client: " << e.what() << '\n';
    return 1;
}
