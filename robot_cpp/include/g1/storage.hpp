#pragma once
#include <cstdint>
#include <mutex>
#include <string>
#include <nlohmann/json.hpp>

namespace g1 {
class Storage {
  public:
    Storage(std::string key_dir, std::string mac_token, std::string boot_id);
    // null disables capture, false permits a first capture after a boot change,
    // and a 14-vector is the authenticated reference for the current boot.
    nlohmann::json home();
    void save_home(const nlohmann::json &q);
    // A taught pose belongs to the robot across boots. An unreadable entry must
    // not silently select a different return target.
    bool has_custom_home() const;
    nlohmann::json custom_home();
    void save_custom_home(const nlohmann::json &q);
    bool locked() const;
    void persist_lock();
    // Call only after a successful, authorized reset of a known marker.
    void clear_lock();
    // A planned service replacement must not acknowledge a software stop.
    // This marker is independent of the non-resumable maintenance lock.
    std::string saved_emergency() const;
    void keep_emergency(const std::string &reason);
    void clear_emergency();

  private:
    std::string dir_, boot_, key_, custom_key_;
    mutable std::mutex mutex_;
};

// now_ns must be on the hand service CLOCK_MONOTONIC. Only the recorder
// requests the original diagnostic packets, separate from accepted readings.
nlohmann::json tactile(const std::string &dir, std::int64_t now_ns, bool include_diagnostics = false);
} // namespace g1
