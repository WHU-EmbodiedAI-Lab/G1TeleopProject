#pragma once
#include "g1/net.hpp"
namespace g1 {
constexpr size_t preview_max_bytes = preview_budget(PreviewQuality::legacy);
// Camera worker only. Called once per exposure, never to synthesize frames.
class PreviewCadence {
    int rate_ = 0;
    double next_ = 0;

  public:
    bool due(double stamp, double source_rate, int target);
};

class Cameras {
    struct Impl;
    std::unique_ptr<Impl> impl;

  public:
    using Observer = std::function<void(const std::string &, const Image &)>;
    explicit Cameras(const Json &);
    ~Cameras();
    // The observer gets each raw exposure, independently of preview demand.
    // It must enqueue only. Clear it before destroying the destination. Clearing
    // waits for in-flight callbacks on all three lanes to return.
    void on_image(Observer callback);
    Image get(const std::string &name);
    // Non-blocking: registers demand, returns the latest frame in this profile.
    Image preview(const std::string &name, int fps, PreviewQuality quality);
};
Bytes resized_preview(const Bytes &source);
Bytes resized_preview(const Bytes &source, PreviewQuality quality);
} // namespace g1
