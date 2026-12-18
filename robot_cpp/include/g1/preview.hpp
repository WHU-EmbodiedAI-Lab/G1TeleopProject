#pragma once
#include <cstddef>

namespace g1 {
// Each USB capture can feed several independent, bounded JPEG profiles.
enum class PreviewQuality { legacy, smooth, balanced, detail };
constexpr std::size_t preview_budget(PreviewQuality quality) {
    switch (quality) {
    case PreviewQuality::smooth: return 12 * 1024;
    case PreviewQuality::balanced: return 20 * 1024;
    case PreviewQuality::detail: return 36 * 1024;
    case PreviewQuality::legacy: return 24 * 1024;
    }
    return 0;
}
// Time to ACK includes transfer, decode and delivery to the head-mounted display.
// Raise quality only on sustained headroom. Drop back quickly when latency rises.
class AdaptivePreview {
    PreviewQuality level_ = PreviewQuality::smooth;
    int fast_ = 0, slow_ = 0;
  public:
    PreviewQuality quality() const { return level_; }
    void sample(int fps, double seconds) {
        const auto periods = seconds * fps;
        fast_ = periods < .72 ? fast_ + 1 : 0;
        slow_ = periods > 1.15 ? slow_ + 1 : 0;
        if (periods >= 2. || slow_ >= 3) {
            level_ = PreviewQuality::smooth;
            fast_ = slow_ = 0;
        } else if (fast_ >= 3 * fps) {
            level_ = PreviewQuality::balanced;
            fast_ = slow_ = 0;
        }
    }
};
} // namespace g1
