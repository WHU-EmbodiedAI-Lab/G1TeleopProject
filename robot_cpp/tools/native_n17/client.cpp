// Only explicit --execute or a matching dispatch after --prepare can submit targets.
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
#include <future>
#include <iostream>
#include <memory>
#include <poll.h>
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
struct ResponseBuffer {
    size_t limit;
    string bytes;
};
size_t append(char *p, size_t size, size_t count, void *dest) {
    auto &out = *static_cast<ResponseBuffer *>(dest);
    if (!size || count > (out.limit - out.bytes.size()) / size)
        return 0;
    out.bytes.append(p, size * count);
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
    ResponseBuffer output{(route == "observation12000" ? 24u : 8u) * 1024 * 1024, {}};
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
    auto response = J::parse(output.bytes, nullptr, false);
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
    std::array<std::unique_ptr<retina::FrontRectifier>, 2> wrists;
    J info;

    bool three_views() const { return bool(wrists[0]) && bool(wrists[1]); }
    const char *route() const { return three_views() ? "observation12000" : "observation"; }

    void load(const std::filesystem::path &dir, const string &expected = {}, bool multi = false) {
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
            using View = retina::FrontRectifier::View;
            map = std::make_unique<retina::FrontRectifier>(intr, ext, "front",
                                                           multi ? View::training_wide : View::legacy_square);
            const auto &k = intr.at("K");
            info = {{"valid", true}, {"id", id}, {"fx", k[0][0]}, {"fy", k[1][1]},
                    {"cx", k[0][2]}, {"cy", k[1][2]},
                    {"rectified_fx", intr.at("rectified_preview").at("K")[0][0]},
                    {"origin_m", map->origin()}, {"center_ray_torso", map->ray(959.5, 539.5)},
                    {"motion_validated", ext.value("motion_validated", false)}};
            if (multi) {
                // The controller pins the front calibration and hand-eye file.
                // That same file binds each wrist to its own serial port,
                // parent frame and complete intrinsics file digest.
                for (size_t i = 0; i < wrists.size(); ++i) {
                    const string key = i ? "right" : "left";
                    const string port = i ? "2.1.4" : "2.1.2";
                    const string filename = key + "-1920x1080.json";
                    error = "invalid_camera_intrinsics";
                    const auto data = calibration_file(dir / filename, error);
                    const auto params = J::parse(data);
                    require(params.at("camera") == key && params.at("port") == port &&
                                params.at("model") == "fisheye" && params.at("image_size") == size, error);
                    error = "invalid_camera_extrinsics";
                    const auto &wrist = ext.at("mounts").at(key);
                    require(wrist.at("port") == port && wrist.at("intrinsics_file") == filename, error);
                    require(wrist.at("intrinsics_sha256") == sha256(data.data(), data.size()),
                            "camera_pair_mismatch");
                    wrists[i] = std::make_unique<retina::FrontRectifier>(params, ext, key, View::training_wide);
                    info[key + "_rectified_fx"] = params.at("rectified_preview").at("K")[0][0];
                }
            }
        } catch (const J::exception &) {
            throw std::runtime_error(error);
        }
    }

    // Diagnostic metadata is local. Preserve the server's raw observation ID on the wire.
    void describe(J &result, const J &obs, const retina::Bytes &rgb, bool first) const {
        if (map) {
            result["camera_id"] = info.at("id");
            result["camera_view"] = three_views() ? "front_left_right_rectified" : "front_rectified";
            if (three_views()) {
                result["num_images"] = 3;
                result["camera_spread_ms"] = obs.at("camera_spread_ms");
                result["profile"] = obs.at("profile");
            }
            if (first)
                result["model_rgb_sha256"] = sha256(rgb.data(), rgb.size());
        }
    }
};

// A handoff invalidates the previous epoch's observations. Briefly wait
// for a synchronized measurement in either mode. Never retry a target.
J fetch_observation(int port, const string &token, const Camera &camera) {
    for (int read = 0;; ++read) {
        try {
            return request_json(port, token, camera.route());
        } catch (const Rejected &e) {
            if (read >= 5 || e.fields.at("error") != "sample_unavailable")
                throw;
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
    }
}

retina::Bytes jpeg(const J &obs, const char *field, const char *id) {
    const auto &text = obs.at(field).get_ref<const string &>();
    require(text.size() >= 4 && text.size() % 4 == 0, "Invalid JPEG encoding");
    retina::Bytes bytes(text.size() / 4 * 3);
    int n =
        EVP_DecodeBlock(bytes.data(), reinterpret_cast<const unsigned char *>(text.data()), int(text.size()));
    require(n > 2, "Invalid base64");
    bytes.resize(n - (text.back() == '=') - (text[text.size() - 2] == '='));
    require(sha256(bytes.data(), bytes.size()) == obs.at(id), "Frame hash mismatch");
    return bytes;
}

retina::Bytes images(const J &obs, const Camera &camera) {
    if (!camera.three_views())
        return retina::prepare(jpeg(obs, "jpeg_base64", "image_id"), camera.map.get());
    require(obs.at("profile") == "checkpoint-12000", "profile_mismatch");
    const auto &spread = obs.at("camera_spread_ms");
    require(spread.is_number() && spread >= 0 && spread < 50, "camera_not_synchronized");
    const char *keys[] = {"jpeg_base64", "left_jpeg_base64", "right_jpeg_base64"};
    const char *ids[] = {"front_image_id", "left_image_id", "right_image_id"};
    string hashes;
    for (auto id : ids) {
        const auto &hash = obs.at(id).get_ref<const string &>();
        require(hash.size() == 64, "frame_hash_mismatch");
        hashes += hash;
    }
    require(sha256(hashes.data(), hashes.size()) == obs.at("image_id"), "frame_hash_mismatch");
    // Each camera owns a separate calibration map and JPEG decoder.
    // Preserve the training order independently of completion order.
    auto prepare = [&](size_t i) {
        const auto &map = i ? camera.wrists[i-1] : camera.map;
        return retina::prepareWide(jpeg(obs, keys[i], ids[i]), *map);
    };
    auto left = std::async(std::launch::async, prepare, 1);
    auto right = std::async(std::launch::async, prepare, 2);
    auto batch = prepare(0);
    batch.reserve(3 * 256 * 448 * 3);
    for (auto *work : {&left, &right}) {
        auto view = work->get();
        batch.insert(batch.end(), view.begin(), view.end());
    }
    return batch;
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
    std::vector<unsigned char> rgb((manifest.value("num_images", 1) == 3 ? 3 * 448 : 256) * 256 * 3);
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

// The controller supplies the Qwen IDs in the same envelope as the original
// text. Never execute the checkpoint's default task on an encoding error.
void apply_instruction(StageC &engine, J &manifest, const string &encoded) {
#ifdef G1_WITH_TENSORRT
    throw std::runtime_error("instruction_incompatible");
#else
    require(encoded.size() >= 4 && encoded.size() <= 3200 && encoded.size() % 4 == 0, "invalid_instruction");
    string bytes(encoded.size() / 4 * 3, '\0');
    const auto n = EVP_DecodeBlock(reinterpret_cast<unsigned char *>(bytes.data()),
                                   reinterpret_cast<const unsigned char *>(encoded.data()), int(encoded.size()));
    require(n > 2, "invalid_instruction");
    bytes.resize(n - (encoded.back() == '=') - (encoded[encoded.size() - 2] == '='));
    const auto body = J::parse(bytes, nullptr, false);
    require(body.is_object() && body.size() == 2 && body.contains("ids") && body.at("ids").is_array() &&
            body.at("ids").size() >= 72 && body.at("ids").size() <= 199 &&
            body.contains("text") && body.at("text").is_string(), "invalid_instruction");
    const auto &text = body.at("text").get_ref<const string &>();
    require(!text.empty() && text.size() <= 512 && text.find_first_not_of(" \n") != string::npos &&
            text.find("<|") == string::npos && text.find("|>") == string::npos &&
            std::none_of(text.begin(), text.end(), [](unsigned char c) { return (c < 32 && c != 10) || c == 127; }),
            "invalid_instruction");
    for (const auto &id : body.at("ids"))
        require(id.is_number_integer() && id >= 0 && id < 151936, "invalid_instruction");
    require(manifest.contains("model") && manifest.at("model").is_object() &&
            manifest.at("model").contains("language") && manifest.at("model").at("language").is_string(),
            "instruction_incompatible");
    const auto &language = manifest.at("model").at("language").get_ref<const string &>();
    require(language.size() == 64 && language.find_first_not_of("0123456789abcdef") == string::npos,
            "instruction_incompatible");
    const char *home = std::getenv("HOME");
    require(home && *home == '/', "instruction_table_unavailable");
    const string path = string(home) + "/.local/share/g1-stage-c/language/" + language + ".bf16";
    engine.set_prompt(path, body.at("ids").get<std::vector<int64_t>>());
    manifest["prompt"] = text;
#endif
}

// One process owns a single prepared model. Accept exactly one complete line
// from its supervisor, after warm-up. EOF before a command cancels preparation.
bool wait_for_dispatch(const J &manifest, g1::Id epoch, g1::Id runtime, bool custom) {
    const auto side = manifest.at("side").get<string>();
    J ready{{"mode", "ready"}, {"side", side}, {"epoch", epoch}, {"runtime_id", runtime}};
    if (manifest.value("num_images", 1) == 3)
        ready["control_profile"] = "checkpoint-12000";
    if (custom) {
        ready["instruction_active"] = true;
        ready["prompt"] = manifest.at("prompt");
    } else if (manifest.contains("prompt") && manifest.at("prompt").is_string()) {
        const auto &prompt = manifest.at("prompt").get_ref<const string &>();
        if (!prompt.empty() && prompt.size() <= 512 &&
            std::none_of(prompt.begin(), prompt.end(), [](unsigned char c) { return c < 32 || c == 127; }))
            ready["prompt"] = prompt;
    }
    // A command queued during model loading must not start motion on warm-up.
    pollfd input{STDIN_FILENO, POLLIN, 0};
    const int pending = poll(&input, 1, 0);
    require(pending == 0 || (pending > 0 && std::cin.peek() == std::char_traits<char>::eof()),
            "invalid_dispatch");
    std::cout << ready.dump() << std::endl;
    require(std::cout.good(), "supervisor_unavailable");
    if (std::cin.peek() == std::char_traits<char>::eof())
        return false;
    const string expected = "execute " + side + " " + std::to_string(epoch) + " " + std::to_string(runtime) + "\n";
    for (char c : expected)
        require(std::cin.get() == c, "invalid_dispatch");
    return true;
}

// PC2 normalizes observations with the server's deployment statistics. A
// model shipping its own statistics must use them for both input and output.
StageC::State model_state(const J &obs, const J *custom_stats) {
    auto state = obs.at("normalized_state").get<StageC::State>();
    for (float x : state)
        require(x >= -1 && x <= 1, "Invalid normalized state");
    if (custom_stats) {
        // Match N17::observe's float32 conversion and near-zero range rule.
        const auto &bounds = custom_stats->at("state");
        for (size_t j = 0; j < state.size(); ++j) {
            const auto q = obs.at("state_rad").at(j).get<float>();
            require(std::isfinite(q), "invalid_observation");
            const auto lo = bounds.at("q01").at(j).get<double>();
            const auto hi = bounds.at("q99").at(j).get<double>();
            state[j] = 0;
            if (hi - lo > 1e-8 + 1e-5 * std::abs(lo)) {
                float unit = static_cast<float>((q - lo) / (hi - lo));
                state[j] = std::clamp(2.f * unit - 1.f, -1.f, 1.f);
            }
        }
    }
    return state;
}

// Only the first target may claim control. Elapsed predictions are skipped.
// Continue with a new observation from the same instance and epoch. Never resend a target or reacquire after losing the epoch.
int execute_loop(int port, const string &token, StageC &engine, const g1::N17 &adapter, const J &manifest,
                 const J &profile, int samples, double interval, g1::Id runtime, g1::Id epoch,
                 const Camera &camera, bool custom_stats) {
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
            auto obs = fetch_observation(port, token, camera);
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
            auto rgb = images(obs, camera);
            camera.describe(result, obs, rgb, attempt == 0);
            auto state = model_state(obs, custom_stats ? &profile : nullptr);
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
    if (argc >= 2 && (string(argv[1]) == "--check-camera" || string(argv[1]) == "--check-rig")) {
        try {
            require(argc == 3 && *argv[2], "invalid_camera_calibration");
            camera.load(argv[2], {}, string(argv[1]) == "--check-rig");
            std::cout << camera.info.dump() << '\n';
            return 0;
        } catch (const std::exception &e) {
            const string error = symbol(e.what()) ? e.what() : "invalid_camera_calibration";
            std::cout << J{{"valid", false}, {"error", error}}.dump() << '\n';
            return 1;
        }
    }
    string camera_dir, camera_id;
    string folder, key, expected_side, instruction, stats = "config/n17_stats.json";
    int port = 0, runs = 0, samples = 1;
    bool live = false, execute = false, prepare = false;
    g1::Id expected_runtime = 0, expected_epoch = 0;
    double interval = 0;
    for (int i = 1; i < argc; ++i) {
        string arg = argv[i];
        if (arg == "--allow-live-read-only") {
            live = true;
            continue;
        }
        if (arg == "--execute" || arg == "--prepare") {
            require(!execute && !prepare, "invalid_arguments");
            execute = arg == "--execute";
            prepare = arg == "--prepare";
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
        else if (arg == "--instruction-b64") {
            require(instruction.empty() && *argv[i], "invalid_instruction");
            instruction = argv[i];
        } else if (arg == "--expected-side") {
            require(expected_side.empty() && (string(argv[i]) == "left" || string(argv[i]) == "right"),
                    "invalid_expectation");
            expected_side = argv[i];
        } else if (arg == "--expected-runtime" || arg == "--expected-epoch") {
            auto &id = arg == "--expected-runtime" ? expected_runtime : expected_epoch;
            require(!id, "duplicate_expectation");
            id = count_arg(argv[i], g1::max_id);
        } else
            throw std::runtime_error("Unknown option");
    }
    // The console sampled both before launching. Bind the first post-warmup
    // observation to that exact session, even if model loading took seconds.
    const bool controls = execute || prepare;
    require(instruction.empty() || prepare || live, "invalid_instruction");
    if (prepare)
        require(!expected_side.empty() && expected_runtime && expected_epoch, "invalid_expectation");
    else
        require(expected_side.empty() && ((!expected_runtime && !expected_epoch) ||
                                          (execute && expected_runtime && expected_epoch)), "invalid_expectation");
    require(!folder.empty() &&
                (runs ? (port == 0 && key.empty() && !live && !controls && samples == 1)
                      : (port > 0 && !key.empty() && !(live && controls))),
            "Use --model DIR [--stats FILE] with --benchmark N, or --port N --token-file FILE "
            "[--camera-calibration DIR [--camera-id ID]] [--samples N] "
            "[--execute [--interval S] [--expected-runtime ID --expected-epoch ID] "
            "| --prepare --expected-side SIDE --expected-runtime ID --expected-epoch ID]");
    require((!camera_dir.empty() || camera_id.empty()) && (!runs || camera_dir.empty()),
            "invalid_camera_calibration");
    namespace fs = std::filesystem;
    if (prepare)
        require(fs::is_regular_file(folder + "/manifest.json") && fs::is_regular_file(folder + artifact),
                "model_unavailable");
    auto manifest = J::parse(std::ifstream(folder + "/manifest.json"), nullptr, false);
    require(manifest.is_object(), "model_unavailable");
    const bool multi = manifest.contains("num_images") && manifest.at("num_images") == 3;
    if (manifest.contains("num_images"))
        require(manifest.at("num_images").is_number_integer() && (manifest.at("num_images") == 1 || multi),
                "model_incompatible");
    if (multi) {
        const auto &meta = manifest.at("model");
        require(manifest.at("image_width") == 448 && manifest.at("image_height") == 256 &&
                    meta.at("image_slots") == 3 &&
                    meta.at("visual_inputs") == J::array({"ego_view", "wrist_left", "wrist_right"}),
                "model_incompatible");
        require(runs || !camera_dir.empty(), "invalid_camera_calibration");
        // The left task shares the right task's graph. Never fall through
        // to the baked-in right prompt when the left instruction is absent.
        require(manifest.at("side") != "left" || !instruction.empty() ||
                    manifest.contains("default_instruction_b64"), "invalid_instruction");
    }
    if (!camera_dir.empty())
        camera.load(camera_dir, camera_id, multi);
    const auto local_stats = fs::path(folder) / "n17_stats.json";
    const bool custom_stats = fs::exists(fs::symlink_status(local_stats));
    require(!multi || custom_stats, "model_stats_invalid");
    if (custom_stats) {
        require(fs::is_regular_file(local_stats), "model_stats_invalid");
        stats = local_stats.string();
    }
    auto profile = J::parse(std::ifstream(stats), nullptr, false);
    require(profile.is_object(), "model_stats_invalid");
    require(manifest.at("profile") == "g1.brainco.stage_c.v1" &&
                (manifest.at("side") == "left" || manifest.at("side") == "right"),
            "model_incompatible");
    require(manifest.value("backend", prepare ? "" : "libtorch") == backend,
            "model_incompatible");
    if (prepare) {
        require(manifest.at("side") == expected_side, "model_side_mismatch");
#ifdef __APPLE__
        require(manifest.at("device") == "mps", "model_incompatible");
#else
        require(manifest.at("device") == "cuda", "model_incompatible");
#endif
    }
    g1::N17 adapter(stats);
    auto token = runs ? string{} : read_token(key);
    auto load_started = TimingClock::now();
    StageC engine(folder + artifact, manifest.at("device").get<string>());
    if (!instruction.empty())
        apply_instruction(engine, manifest, instruction);
    else if (multi && manifest.contains("default_instruction_b64"))
        apply_instruction(engine, manifest, manifest.at("default_instruction_b64").get<string>());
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
        std::vector<unsigned char> warm((multi ? 3 * 448 : 256) * 256 * 3, 0);
        // TorchScript may specialize the graph after the profiling pass.
        // Keep that latency outside the first real observation's horizon.
        engine.infer(warm, {});
        engine.infer(warm, {});
    }
#endif
    auto warmed = TimingClock::now();
    require(!curl_global_init(CURL_GLOBAL_DEFAULT), "curl_global_init");
    if (controls) {
        if (prepare && !wait_for_dispatch(manifest, expected_epoch, expected_runtime, !instruction.empty())) {
            curl_global_cleanup();
            return 0;
        }
        // Fetch only fresh observations after dispatch. The first observation
        // must match both counters captured before model loading began.
        const int code = execute_loop(port, token, engine, adapter, manifest, profile, samples, interval,
                                      expected_runtime, expected_epoch, camera, custom_stats);
        curl_global_cleanup();
        return code;
    }
    for (int sample = 0; sample < samples; ++sample) {
        CycleTimes timer;
        auto obs = fetch_observation(port, token, camera);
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
                    obs.at("state_rad").is_array() && obs.at("state_rad").size() == 26 &&
                    obs.at("valid_steps") == 16 && obs.at("padded_steps") == 40 && obs.at("step_ms") == 50,
                "Observation profile mismatch");
        for (const auto &coordinate : obs.at("normalized_state"))
            require(coordinate.is_number(), "Expected a numeric normalized state");
        auto rgb = images(obs, camera);
        J result = J::object();
        camera.describe(result, obs, rgb, sample == 0);
        auto state = model_state(obs, custom_stats ? &profile : nullptr);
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
    const bool preparing = std::find(argv + 1, argv + argc, string("--prepare")) != argv + argc;
    if (preparing || std::find(argv + 1, argv + argc, string("--execute")) != argv + argc) {
        string msg = e.what();
        string error = symbol(msg) ? msg : "initialization_failed";
        if (msg == "Cannot open the TensorRT plan")
            error = "tensorrt_plan_unavailable";
        if (msg == "Invalid private token file" || msg == "Invalid token")
            error = "invalid_token";
        if (preparing && msg.rfind("n17_", 0) == 0)
            error = "model_stats_invalid";
        std::cout << J{{"mode", preparing ? "prepare" : "execute"}, {"backend", backend},
                       {"accepted", false}, {"error", error}}.dump()
                  << std::endl;
        return 1;
    }
    std::cerr << "Stage C shadow client: " << e.what() << '\n';
    return 1;
}
