#pragma once
#include "front_rectifier.hpp"
#include <turbojpeg.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <stdexcept>
#include <vector>

namespace retina {
// Fixed-size equivalent of the experiment's three unsigned-byte INTER_AREA
// operations. Accumulate horizontal and vertical passes separately in FP32.
inline Bytes crop(const Bytes &src) {
    constexpr int dst = 224, channels = dst * 3;
    constexpr double step = 1080. / dst;
    // The raw path uses the full frame. The rectifier has already selected
    // the central square in destination coordinates.
    const int stride = src.size() == 1080 * 1080 * 3 ? 1080 : 1920;
    if (src.size() != size_t(stride) * 1080 * 3)
        throw std::runtime_error("invalid_camera_frame");
    std::array<std::vector<std::pair<int, float>>, dst> weights;
    for (int i = 0; i < dst; ++i) {
        double lo = step * i, hi = step * (i + 1);
        for (int j = int(lo); j < int(std::ceil(hi)) && j < 1080; ++j) {
            const auto overlap = std::min(hi, j + 1.) - std::max(lo, double(j));
            if (overlap > 1e-6)
                weights[i].emplace_back(j, float(overlap / step));
        }
    }
    Bytes out(dst * channels);
    for (int y = 0; y < dst; ++y) {
        std::array<float, channels> sum{};
        for (auto [sy, wy] : weights[y]) {
            const auto *line = src.data() + (sy * stride + (stride - 1080) / 2) * 3;
            for (int x = 0; x < dst; ++x)
                for (int c = 0; c < 3; ++c) {
                    float h = 0;
                    for (auto [sx, wx] : weights[x])
                        h = std::fma(wx, float(line[3 * sx + c]), h);
                    sum[3 * x + c] = std::fma(h, wy, sum[3 * x + c]);
                }
        }
        for (int i = 0; i < channels; ++i)
            out[y * channels + i] = static_cast<unsigned char>(std::clamp(std::lrint(sum[i]), 0L, 255L));
    }
    return out;
}

inline Bytes expand(const Bytes &src, int size, int stride, int offset, int outWidth = 256,
                    int cropWidth = 0, int startX = 0) {
    // Upsampling by area uses two taps per axis with 11-bit coefficients.
    struct Tap {
        int i, j, u, v;
    };
    auto taps = [](int n, int output, int start) {
        std::vector<Tap> result(output);
        for (int k = 0; k < output; ++k) {
            int i = (k * n) / output;
            double w = std::max(0., (k + 1.) - (i + 1.) * output / n);
            int v = int(std::lrint(float(w) * 2048.f));
            result[k] = {i + start, std::min(i + 1, n - 1) + start, 2048 - v, v};
        }
        return result;
    };
    const auto xTaps = taps(cropWidth ? cropWidth : size, outWidth, cropWidth ? startX : offset);
    const auto yTaps = taps(size, 256, offset);
    Bytes out(outWidth * 256 * 3);
    auto *dst = out.data();
    for (auto y : yTaps)
        for (auto x : xTaps)
            for (int c = 0; c < 3; ++c) {
                auto one = [&](int row, int weight) {
                    const auto *row0 = src.data() + row * stride * 3 + c;
                    return (((x.u * row0[x.i * 3] + x.v * row0[x.j * 3]) >> 4) * weight) >> 16;
                };
                *dst++ = static_cast<unsigned char>((one(y.i, y.u) + one(y.j, y.v) + 2) >> 2);
            }
    return out;
}

inline Bytes decode(const Bytes &jpeg) {
    std::unique_ptr<void, decltype(&tjDestroy)> decoder(tjInitDecompress(), tjDestroy);
    int width = 0, height = 0, sampling = 0, color = 0;
    if (!decoder ||
        tjDecompressHeader3(decoder.get(), jpeg.data(), jpeg.size(), &width, &height, &sampling, &color) ||
        width != 1920 || height != 1080)
        throw std::runtime_error("Invalid camera JPEG");
    Bytes full(width * height * 3);
    if (tjDecompress2(decoder.get(), jpeg.data(), jpeg.size(), full.data(), width, 0, height, TJPF_RGB,
                      TJFLAG_ACCURATEDCT))
        throw std::runtime_error("JPEG decode failed");
    return full;
}

inline Bytes prepare(const Bytes &jpeg, const FrontRectifier *camera = nullptr) {
    Bytes full = decode(jpeg);
    if (camera)
        full = camera->rectifiedSquare(full);
    return expand(expand(crop(full), 224, 224, 0), 243, 256, 6);
}

// The three-view training loader keeps the 16:9 image. The evaluation
// transform resizes its short side twice using INTER_AREA, with a centered
// 95% crop in between. All three encoders see the same spatial transform.
inline Bytes prepareWide(const Bytes &jpeg, const FrontRectifier &camera) {
    const auto src = camera.trainingView(decode(jpeg));
    using Weights = std::vector<std::vector<std::pair<int, float>>>;
    auto area = [](int input, int output) {
        Weights taps(output);
        const double scale = double(input) / output;
        for (int x = 0; x < output; ++x) {
            const double l = scale * x, r = scale * (x + 1);
            for (int i = int(l); i < input && i < r; ++i) {
                const auto overlap = std::min(r, i + 1.) - std::max(l, double(i));
                if (overlap > 1e-6)
                    taps[x].emplace_back(i, float(overlap / scale));
            }
        }
        return taps;
    };
    constexpr int w = 455, h = 256, finalWidth = 448;
    static const auto xArea = area(640, w), yArea = area(360, h);
    Bytes resized(w * h * 3);
    auto pixel = [](float value) {
        return static_cast<unsigned char>(std::clamp(std::lrint(value), 0L, 255L));
    };
    for (int y = 0; y < h; ++y) {
        std::array<float, w * 3> sum{};
        for (auto [sy, wy] : yArea[y]) {
            const auto *row = src.data() + 640 * sy * 3;
            for (int x = 0; x < w; ++x)
                for (int c = 0; c < 3; ++c) {
                    float v = 0;
                    for (auto [sx, wx] : xArea[x])
                        v = std::fma(wx, float(row[3 * sx + c]), v);
                    sum[3 * x + c] = std::fma(wy, v, sum[3 * x + c]);
                }
        }
        std::transform(sum.begin(), sum.end(), resized.begin() + y * w * 3, pixel);
    }
    const Bytes expanded = expand(resized, 243, w, 6, w, 432, 11);
    // Qwen smart_resize rounds the width to a multiple of 32. Height
    // already matches. Use antialiased bicubic weights at pixel centres.
    static const auto bicubic = [] {
        constexpr double scale = double(w) / finalWidth;
        Weights taps(finalWidth);
        for (int x = 0; x < finalWidth; ++x) {
            const double center = (x + .5) * scale - .5;
            double total = 0;
            for (int i = std::max(0, int(std::ceil(center - 2 * scale))); i < w && i <= center + 2 * scale; ++i) {
                const double d = std::abs(i - center) / scale;
                const double weight = d < 1 ? (1.5 * d - 2.5) * d * d + 1.
                                            : ((-.5 * d + 2.5) * d - 4.) * d + 2.;
                taps[x].emplace_back(i, float(weight));
                total += weight;
            }
            for (auto &tap : taps[x])
                tap.second = float(tap.second / total);
        }
        return taps;
    }();
    Bytes out(finalWidth * h * 3);
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < finalWidth; ++x)
            for (int c = 0; c < 3; ++c) {
                float v = 0;
                for (auto [sx, wx] : bicubic[x])
                    v = std::fma(wx, float(expanded[3 * (y * w + sx) + c]), v);
                out[3 * (y * finalWidth + x) + c] = pixel(v);
            }
    return out;
}
} // namespace retina
