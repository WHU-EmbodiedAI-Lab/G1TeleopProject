#pragma once

// Optional read-only extension of the existing hand owner's worker.
// No additional threads, transport handles, device configuration or motor writes.
#include "stark-sdk.h"
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <memory>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

// Old libraries need to keep running their original motor service. An absent
// optional function makes the entire tactile path unavailable on the target.
#if defined(__linux__) && (defined(__GNUC__) || defined(__clang__))
#pragma weak stark_get_touch_sensor_type
#pragma weak stark_uses_revo2_touch_api
#pragma weak stark_get_touch_vendor
#pragma weak stark_get_touch_status
#pragma weak free_touch_finger_data
#endif

namespace g1_touch {
class Reader {
    using Clock = std::chrono::steady_clock;
    using Ms = std::chrono::milliseconds;
    int dir_ = -1;
    DeviceHandler* handle_ = nullptr;  // borrowed from this worker only
    uint8_t id_ = 0;
    const char* side_ = nullptr;
    Clock::time_point next_{};
    bool enabled_ = false;
    bool announced_ = false;
    unsigned missed_ = 0;
    Clock::time_point warn_after_{};

    void backoff(const char* reason) noexcept {
        const auto now = Clock::now();
        next_ = now + Ms(250 << missed_);
        if (missed_ < 5) ++missed_;
        if (now >= warn_after_) {
            std::fprintf(stderr, "[touch] %s: retry deferred (%s)\n", side_, reason);
            warn_after_ = now + std::chrono::seconds(30);
        }
    }

    void disable(const char* reason) noexcept {
        enabled_ = false;
        std::fprintf(stderr, "[touch] %s: disabled (%s)\n", side_, reason);
    }

    static bool sdk_available() noexcept {
#if defined(__linux__) && (defined(__GNUC__) || defined(__clang__))
        return stark_get_touch_sensor_type && stark_uses_revo2_touch_api &&
               stark_get_touch_vendor && stark_get_touch_status && free_touch_finger_data;
#else
        // Non-Linux offline builds link to the test's fake SDK only.
        return true;
#endif
    }

    static uint64_t monotonic_ns() noexcept {
        struct timespec t{};
        if (::clock_gettime(CLOCK_MONOTONIC, &t) != 0) return 0;
        return uint64_t(t.tv_sec) * 1000000000ULL + uint64_t(t.tv_nsec);
    }

    std::string encode(const CTouchFingerData& data, uint64_t stamp) const {
        std::ostringstream out;
        out << R"({"schema":"stark.revo2.v1","simulation":false,"side":")" << side_
            << R"(","hardware_type":6,"touch_vendor":1,"measured_ns":)" << stamp
            << R"(,"fingers":[)";
        for (int i = 0; i < 5; ++i) {
            if (i) out << ',';
            const auto& f = data.items[i];
            // Sequence number in the high byte, per-finger flags in the low byte.
            // Preserve both for the consumer to validate and report individually.
            out << R"({"status":)" << unsigned(f.status) << R"(,"values":[)"
                << f.normal_force1 << ',' << f.normal_force2 << ',' << f.normal_force3 << ','
                << f.tangential_force1 << ',' << f.tangential_force2 << ',' << f.tangential_force3 << ','
                << f.tangential_direction1 << ',' << f.tangential_direction2 << ',' << f.tangential_direction3 << ','
                << f.self_proximity1 << ',' << f.self_proximity2 << ',' << f.mutual_proximity << "]}";
        }
        out << "]}";
        return out.str();
    }

    bool save(const std::string& data) const noexcept {
        if (data.empty() || data.size() > 4096) return false;
        char name[48], temp[80];
        std::snprintf(name, sizeof name, "%s.touch.json", side_);
        std::snprintf(temp, sizeof temp, ".%s-%ld.touch.tmp", side_, long(::getpid()));
        int fd = ::openat(dir_, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd < 0) return false;
        const bool complete = ::write(fd, data.data(), data.size()) == ssize_t(data.size());
        const bool closed = ::close(fd) == 0;
        if (complete && closed && ::renameat(dir_, temp, dir_, name) == 0) return true;
        ::unlinkat(dir_, temp, 0);
        return false;
    }

public:
    Reader(DeviceHandler* handle, uint8_t id, const std::string& side, unsigned hardware) noexcept {
        const char* opt = std::getenv("G1_TACTILE_ENABLE");
        const char* path = std::getenv("G1_TACTILE_DIR");
        if (!opt || std::strcmp(opt, "revo2-capacitive") || !path || path[0] != '/' ||
            !handle || (side != "left" && side != "right") || hardware != 6 || !sdk_available()) return;
        dir_ = ::open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
        struct stat info{};
        if (dir_ < 0 || ::fstat(dir_, &info) != 0 || info.st_uid != ::geteuid() ||
            (info.st_mode & 07777) != 0700) return;
        // Hardware classification alone is insufficient. Query vendor once on
        // the owner's existing handle. Never enable, zero or calibrate a sensor.
        side_ = side == "left" ? "left" : "right";
        if (stark_get_touch_sensor_type(hardware) != 1 || !stark_uses_revo2_touch_api(hardware))
            { disable("incompatible SDK"); return; }
        const auto vendor = stark_get_touch_vendor(handle, id);
        std::fprintf(stderr, "[touch] %s: hardware=%u vendor=%u\n", side_, hardware, unsigned(vendor));
        if (vendor != 1) { disable("unconfirmed capacitive sensor"); return; }
        handle_ = handle;
        id_ = id;
        enabled_ = true;
    }

    ~Reader() { if (dir_ >= 0) ::close(dir_); }
    Reader(const Reader&) = delete;
    Reader& operator=(const Reader&) = delete;

    void poll(Clock::time_point deadline) noexcept {
        if (!enabled_) return;
        const auto begin = Clock::now();
        if (begin < next_ || deadline - begin < Ms(20)) return;
        next_ = begin + Ms(95);
        try {
            // Stamp at the start of acquisition, never at file-read time.
            const uint64_t stamp = monotonic_ns();
            using Data = std::unique_ptr<CTouchFingerData, decltype(&free_touch_finger_data)>;
            Data sample(stark_get_touch_status(handle_, id_), &free_touch_finger_data);
            if (!sample || !stamp) return backoff("no sensor reply");
            if (Clock::now() + Ms(2) >= deadline) return backoff("late sensor reply");
            if (!announced_) {
                std::fprintf(stderr, "[touch] %s: first read %lld us, status=%u,%u,%u,%u,%u\n",
                    side_, static_cast<long long>(std::chrono::duration_cast<std::chrono::microseconds>(
                        Clock::now() - begin).count()), unsigned(sample->items[0].status),
                    unsigned(sample->items[1].status), unsigned(sample->items[2].status),
                    unsigned(sample->items[3].status), unsigned(sample->items[4].status));
                announced_ = true;
            }
            auto text = encode(*sample, stamp);
            sample.reset();
            if (Clock::now() + Ms(1) >= deadline) return backoff("late encoding");
            if (!save(text)) return disable("sample write failed");
            const auto end = Clock::now();
            if (end >= deadline) return backoff("cycle deadline");
            missed_ = 0;
            // A slow response still inside our budget is usable. Skip a poll
            // instead of permanently losing this hand after one slow turn.
            if (end - begin > Ms(12)) next_ = begin + Ms(175);
        } catch (...) {
            disable("sensor exception");
        }
    }
};
}  // namespace g1_touch
