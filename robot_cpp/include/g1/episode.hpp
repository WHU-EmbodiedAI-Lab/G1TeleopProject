#pragma once
#include <memory>
#include <string>
#include <nlohmann/json.hpp>

namespace g1 {
struct Image;

// The rolling recorder runs independently of manual recording and control.
// No camera callback, sample producer or stop route performs any filesystem I/O.
class EpisodeWriter final {
  public:
    explicit EpisodeWriter(std::string raw_dir, int fps = 30);
    ~EpisodeWriter();
    EpisodeWriter(const EpisodeWriter &) = delete;
    EpisodeWriter &operator=(const EpisodeWriter &) = delete;
    bool start(std::string task, std::string source = "vision");
    bool stop();
    bool append(nlohmann::json frame, std::string jpeg); // legacy paired input

    // All stamps use the PC2 monotonic clock. Capture each exposure only once.
    void capture(nlohmann::json item, double stamp);
    void image(const std::string &name, const Image &image);
    // Freeze a separate [stamp-30, stamp] clip. Does not stop manual recording.
    void emergency(double stamp, const std::string &source);
    // A user-requested snapshot of the same history, with its own outcome
    // and queue. True means accepted, not that a manifest is already on disk.
    bool save_live(double stamp);
    nlohmann::json status() const;

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace g1
