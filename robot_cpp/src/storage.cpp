#include "g1/storage.hpp"
#include "g1/control.hpp"
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <fcntl.h>
#include <map>
#include <random>
#include <set>
#include <stdexcept>
#include <string_view>
#include <system_error>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace g1 {
namespace {
using std::string;
using View = std::string_view;
using Json = nlohmann::json;
constexpr char pose_file[] = "arm-home.json";
constexpr char custom_pose_file[] = "arm-home-custom.json";
constexpr char custom_schema[] = "g1.arm-home.v1";
constexpr char review[] = "operator-review.lock";
constexpr char emergency[] = "software-stop.lock";

void osError(const char *reason) { throw std::system_error(errno, std::generic_category(), reason); }
struct File {
    int fd;
    explicit File(int n) : fd(n) {}
    File(const File &) = delete;
    File &operator=(const File &) = delete;
    ~File() {
        if (fd >= 0)
            ::close(fd);
    }
    struct stat info() const {
        struct stat st{};
        if (fstat(fd, &st))
            osError("fstat");
        return st;
    }
    void sync() const {
        if (fsync(fd))
            osError("fsync");
    }
    void writeAll(View bytes) const {
        while (!bytes.empty()) {
            auto n = write(fd, bytes.data(), bytes.size());
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                osError("write");
            bytes.remove_prefix(static_cast<size_t>(n));
        }
        sync();
    }
    string readExact(const struct stat &st, size_t limit, bool allowReadOnly) const {
        auto mode = st.st_mode & 07777;
        if (!S_ISREG(st.st_mode) || st.st_uid != geteuid() || st.st_nlink != 1 ||
            (mode != 0600 && !(allowReadOnly && mode == 0400)) || st.st_size <= 0 ||
            static_cast<size_t>(st.st_size) > limit)
            throw std::runtime_error("Invalid private file");
        string text(st.st_size + 1, '\0');
        ssize_t n;
        do {
            n = ::read(fd, text.data(), text.size());
        } while (n < 0 && errno == EINTR);
        if (n != st.st_size)
            throw std::runtime_error("Incomplete private file");
        text.pop_back();
        return text;
    }
};
struct PrivateDir : File {
    explicit PrivateDir(const string &path)
        : File(open(path.c_str(), O_DIRECTORY | O_CLOEXEC | O_RDONLY | O_NOFOLLOW)) {
        if (fd < 0)
            osError("open directory");
        const auto st = info();
        if (st.st_uid != geteuid() || (st.st_mode & 07777) != 0700)
            throw std::runtime_error("Invalid private directory");
    }
    bool exists(const char *name, struct stat &st) const {
        if (fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0)
            return true;
        if (errno != ENOENT)
            osError("fstatat");
        return false;
    }
};
constexpr int inputFlags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW;
constexpr int outputFlags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW;

string uuid(View raw) {
    if (raw.substr(0, 9) == "urn:uuid:")
        raw.remove_prefix(9);
    if (raw.size() == 38 && raw.front() == '{' && raw.back() == '}')
        raw = raw.substr(1, 36);
    if (raw.size() != 32 && raw.size() != 36)
        return {};
    string result;
    for (size_t i = 0; i < raw.size(); ++i) {
        char ch = raw[i];
        const size_t n = result.size();
        if (n == 8 || n == 13 || n == 18 || n == 23) {
            result += '-';
            if (raw.size() == 36) {
                if (ch != '-')
                    return {};
                continue;
            }
        }
        if (ch >= 'A' && ch <= 'F')
            ch += 'a' - 'A';
        if (!(ch >= 'a' && ch <= 'f') && !(ch >= '0' && ch <= '9'))
            return {};
        result += ch;
    }
    return result.size() == 36 ? result : "";
}
string hmac256(View key, View payload) {
    unsigned char buf[EVP_MAX_MD_SIZE];
    unsigned int len;
    if (!HMAC(EVP_sha256(), key.data(), static_cast<int>(key.size()),
              reinterpret_cast<const unsigned char *>(payload.data()), payload.size(), buf, &len) ||
        len != 32)
        throw std::runtime_error("HMAC failed");
    return string(reinterpret_cast<char *>(buf), len);
}
string signature(View key, View payload) {
    constexpr char digits[] = "0123456789abcdef";
    string hex;
    for (unsigned char c : hmac256(key, payload)) {
        hex += digits[c >> 4];
        hex += digits[c & 15];
    }
    return hex;
}
bool validPose(const Json &pose) {
    if (pose.is_null())
        return true;
    if (!pose.is_array() || pose.size() != 14)
        return false;
    for (auto &q : pose)
        if (!q.is_number() || !std::isfinite(q.get<double>()))
            return false;
    return true;
}
bool validCustomPose(const Json &pose) {
    return !pose.is_null() && validPose(pose) && valid_arm(pose.get<Arm>());
}
Json readPose(const File &file, const string &key) {
    auto bytes = file.readExact(file.info(), 1024, false);
    if (bytes.size() <= 65 || bytes[64] != ' ')
        return nullptr;
    auto payload = bytes.substr(65);
    auto expected = signature(key, payload);
    if (CRYPTO_memcmp(bytes.data(), expected.data(), 64))
        return nullptr;
    auto tuple = Json::parse(payload);
    if (!tuple.is_array() || tuple.size() != 2 || !tuple[0].is_string() || !validPose(tuple[1]))
        return nullptr;
    return tuple;
}

// Persist the signed record as one rename on the same filesystem. Sign the
// actual compact JSON bytes so either implementation can verify either writer.
void writePose(const PrivateDir &dir, const char *name, const string &tag, const string &key, const Json &pose) {
    if (tag.empty() || !validPose(pose))
        throw std::invalid_argument("Invalid pose tag or data");
    auto payload = Json::array({tag, pose}).dump();
    auto wire = signature(key, payload) + " " + payload;
    std::random_device random;
    const auto tmp = ".arm-home-" + std::to_string(random()) + "-" + std::to_string(random());
    File f(openat(dir.fd, tmp.c_str(), outputFlags, 0600));
    if (f.fd < 0)
        osError("create arm home");
    try {
        f.writeAll(wire);
        if (renameat(dir.fd, tmp.c_str(), dir.fd, name))
            osError("commit arm home");
    } catch (...) {
        unlinkat(dir.fd, tmp.c_str(), 0);
        throw;
    }
    dir.sync();
}

string readTouch(const PrivateDir &dir, const string &side) {
    const auto name = side + ".touch.json";
    for (int attempt = 0; attempt < 2; ++attempt) {
        struct stat before{};
        if (!dir.exists(name.c_str(), before) || !S_ISREG(before.st_mode))
            return {};
        File f(openat(dir.fd, name.c_str(), inputFlags));
        if (f.fd < 0)
            return {};
        const auto st = f.info();
        // The hand service may have atomically replaced our open file.
        if (st.st_nlink == 0 && attempt == 0)
            continue;
        return f.readExact(st, 4096, true);
    }
    return {};
}
void require(bool ok) {
    if (!ok)
        throw std::invalid_argument("Invalid tactile sample");
}
std::uint64_t nonnegative(const Json &v, unsigned bits) {
    require(v.is_number_integer());
    auto value = v.get<std::uint64_t>();
    require(value < (std::uint64_t(1) << bits));
    return value;
}
Json uniqueJson(const string &blob) {
    require(blob.compare(0, 3, "\xef\xbb\xbf") && blob.find('\0') == string::npos);
    std::vector<std::set<string>> keys;
    return Json::parse(blob, [&](int depth, Json::parse_event_t event, Json &value) {
        using Event = Json::parse_event_t;
        require(depth <= 8);
        if (event == Event::object_start)
            keys.emplace_back();
        if (event == Event::key)
            require(keys.back().insert(value.get<string>()).second);
        if (event == Event::object_end)
            keys.pop_back();
        return true;
    });
}

struct Sample {
    std::int64_t stamp;
    string source;
    Json packet;
    Json values = Json::array(), raw = Json::array(), statuses = Json::array(), timeouts = Json::array();
};
Sample readSample(const string &blob, const string &side, bool include_diagnostics) {
    auto row = uniqueJson(blob);
    require(row.is_object() && row.size() == 7 && row.at("schema") == "stark.revo2.v1" &&
            row.at("simulation").is_boolean() && !row.at("simulation").get<bool>() &&
            row.at("side") == side && row.at("fingers").is_array() && row.at("fingers").size() == 5);
    Sample result;
    result.stamp = static_cast<std::int64_t>(nonnegative(row.at("measured_ns"), 63));
    auto hw = nonnegative(row.at("hardware_type"), 8), vendor = nonnegative(row.at("touch_vendor"), 8);
    bool cap = hw == 6 && vendor == 1;
    require(cap || (hw == 7 && vendor == 2));
    result.source = cap ? "stark_get_touch_status.normal_force1" : "PressureDetailedItem.peak9";
    bool any = false, timeout = false;
    for (auto &finger : row.at("fingers")) {
        Json summary, raw, word, diagnostic;
        if (!finger.is_null()) {
            require(finger.is_object() && finger.size() == 2);
            any = true;
            unsigned flags = 0;
            if (cap) {
                const auto status = nonnegative(finger.at("status"), 16);
                flags = status & 255;
                word = status;
            } else
                require(nonnegative(finger.at("sensor_count"), 8) == 9);
            const auto &channels = finger.at(cap ? "values" : "sensors_data");
            require(channels.is_array() && channels.size() == (cap ? 12u : 9u));
            auto values = Json::array();
            double peak = 0;
            for (size_t i = 0; i < channels.size(); ++i) {
                auto value = static_cast<double>(nonnegative(channels[i], i < 9 ? 16 : 32));
                values.push_back(value);
                peak = std::max(peak, value);
            }
            if (!flags) {
                summary = cap ? values[0] : Json(peak);
                raw = std::move(values);
            } else if (flags == 4) {
                timeout = true;
                diagnostic = std::move(values);
            }
        }
        result.values.push_back(summary);
        result.raw.push_back(raw);
        result.statuses.push_back(word);
        result.timeouts.push_back(diagnostic);
    }
    require(any);
    if (!cap)
        result.statuses = nullptr;
    if (!timeout)
        result.timeouts = nullptr;
    if (include_diagnostics)
        result.packet = std::move(row);
    return result;
}

struct Previous {
    std::int64_t stamp = -1;
    string blob;
};
} // namespace

Storage::Storage(string key_dir, string mac_token, string boot_id)
    : dir_(std::move(key_dir)), boot_(uuid(boot_id)), key_(hmac256(mac_token, pose_file)),
      custom_key_(hmac256(mac_token, custom_pose_file)) {}

Json Storage::home() {
    std::lock_guard lock(mutex_);
    if (boot_.empty())
        return nullptr;
    try {
        PrivateDir dir(dir_);
        File file(openat(dir.fd, pose_file, inputFlags));
        if (file.fd < 0) {
            // First install/deleted file: never capture a late pose in this boot.
            if (errno == ENOENT)
                writePose(dir, pose_file, boot_, key_, nullptr);
            return nullptr;
        }
        auto tuple = readPose(file, key_);
        if (tuple.is_null())
            return nullptr;
        auto boot = uuid(tuple[0].get<string>());
        if (boot.empty())
            return nullptr;
        return boot == boot_ ? tuple[1] : Json(false);
    } catch (const std::exception &) {
        return nullptr;
    }
}
void Storage::save_home(const Json &q) {
    std::lock_guard lock(mutex_);
    writePose(PrivateDir(dir_), pose_file, boot_, key_, q);
}
bool Storage::has_custom_home() const {
    std::lock_guard lock(mutex_);
    struct stat st{};
    return PrivateDir(dir_).exists(custom_pose_file, st);
}
Json Storage::custom_home() {
    std::lock_guard lock(mutex_);
    try {
        PrivateDir dir(dir_);
        File file(openat(dir.fd, custom_pose_file, inputFlags));
        if (file.fd < 0)
            return nullptr;
        auto tuple = readPose(file, custom_key_);
        if (tuple.is_null() || tuple[0] != custom_schema || !validCustomPose(tuple[1]))
            return nullptr;
        return tuple[1];
    } catch (const std::exception &) {
        return nullptr;
    }
}
void Storage::save_custom_home(const Json &q) {
    if (!validCustomPose(q))
        throw std::invalid_argument("Invalid taught arm pose");
    std::lock_guard lock(mutex_);
    writePose(PrivateDir(dir_), custom_pose_file, custom_schema, custom_key_, q);
}
bool Storage::locked() const {
    std::lock_guard lock(mutex_);
    struct stat st{};
    return PrivateDir(dir_).exists(review, st);
}
void Storage::persist_lock() {
    std::lock_guard lock(mutex_);
    PrivateDir dir(dir_);
    File marker(openat(dir.fd, review, outputFlags, 0600));
    if (marker.fd >= 0)
        marker.writeAll("operator_restart\n");
    else {
        if (errno != EEXIST)
            osError("create review marker");
        struct stat st{};
        if (!dir.exists(review, st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_uid != geteuid() ||
            (st.st_mode & 077))
            throw std::runtime_error("Unsafe review marker");
    }
    dir.sync();
}
void Storage::clear_lock() {
    std::lock_guard lock(mutex_);
    PrivateDir dir(dir_);
    if (unlinkat(dir.fd, review, 0))
        osError("clear review marker");
    dir.sync();
}

string Storage::saved_emergency() const {
    std::lock_guard lock(mutex_);
    PrivateDir dir(dir_);
    File file(openat(dir.fd, emergency, inputFlags));
    if (file.fd < 0) {
        if (errno == ENOENT)
            return {};
        osError("read software stop");
    }
    auto value = file.readExact(file.info(), 32, false);
    if (value != "mac_stop\n" && value != "vision_stop_emergency\n")
        throw std::runtime_error("Invalid software stop marker");
    value.pop_back();
    return value;
}
void Storage::keep_emergency(const string &reason) {
    if (reason != "mac_stop" && reason != "vision_stop_emergency")
        throw std::invalid_argument("Invalid software stop");
    std::lock_guard lock(mutex_);
    PrivateDir dir(dir_);
    File file(openat(dir.fd, emergency, outputFlags, 0600));
    if (file.fd < 0) {
        if (errno == EEXIST)
            return;
        osError("save software stop");
    }
    file.writeAll(reason + "\n");
    dir.sync();
}
void Storage::clear_emergency() {
    std::lock_guard lock(mutex_);
    PrivateDir dir(dir_);
    if (unlinkat(dir.fd, emergency, 0))
        osError("clear software stop");
    dir.sync();
}

Json tactile(const string &dir, std::int64_t now_ns, bool include_diagnostics) {
    Json out = Json::object();
    for (auto field :
         {"left", "right", "raw_left", "raw_right", "status_left", "status_right", "timeout_left",
          "timeout_right", "left_ns", "right_ns", "left_age_ms", "right_age_ms", "unit", "source", "age_ms"})
        out[string("touch_") + field] = nullptr;
    if (dir.empty() || dir.front() != '/' || now_ns < 0)
        return out;
    // One PC2 directory per configured owner. Never return cached sensor values
    // on a missing/invalid file. Only identical repeats may reuse a timestamp.
    static std::mutex files;
    static std::map<string, Previous> last;
    std::lock_guard lock(files);
    string source;
    double oldest = 0;
    for (const string side : {"left", "right"}) {
        try {
            auto blob = readTouch(PrivateDir(dir), side);
            if (blob.empty())
                continue;
            auto sample = readSample(blob, side, include_diagnostics);
            if (sample.stamp > now_ns || now_ns - sample.stamp >= 250000000)
                continue;
            auto &previous = last[dir + "/" + side];
            if (blob != previous.blob && sample.stamp <= previous.stamp)
                continue;
            previous = {sample.stamp, std::move(blob)};
            const double age = (now_ns - sample.stamp) / 1e6;
            oldest = std::max(oldest, age);
            if (source.empty())
                source = sample.source;
            else if (source != sample.source)
                source = "left=" + source + ", right=" + sample.source;
            out["touch_" + side] = std::move(sample.values);
            out["touch_raw_" + side] = std::move(sample.raw);
            out["touch_status_" + side] = std::move(sample.statuses);
            out["touch_timeout_" + side] = std::move(sample.timeouts);
            out["touch_" + side + "_ns"] = sample.stamp;
            out["touch_" + side + "_age_ms"] = age;
            if (include_diagnostics)
                out["touch_packet_" + side] = std::move(sample.packet);
        } catch (const std::exception &) {
            // Invalid optional telemetry on one side never hides the other.
        }
    }
    if (!source.empty()) {
        out["touch_unit"] = "raw_count";
        out["touch_source"] = source;
        out["touch_age_ms"] = std::nearbyint(oldest * 1000) / 1000;
    }
    return out;
}
} // namespace g1
