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

inline Bytes expand(const Bytes &src, int size, int stride, int offset) {
    // Upsampling by area uses two taps per axis with 11-bit coefficients.
    struct Tap {
        int i, j, u, v;
    };
    std::array<Tap, 256> taps;
    for (int k = 0; k < 256; ++k) {
        int i = (k * size) / 256;
        double w = std::max(0., (k + 1.) - (i + 1.) * 256. / size);
        int v = int(std::lrint(float(w) * 2048.f));
        taps[k] = {i + offset, std::min(i + 1, size - 1) + offset, 2048 - v, v};
    }
    Bytes out(256 * 256 * 3);
    auto *dst = out.data();
    for (auto y : taps)
        for (auto x : taps)
            for (int c = 0; c < 3; ++c) {
                auto one = [&](int row, int weight) {
                    const auto *row0 = src.data() + row * stride * 3 + c;
                    return (((x.u * row0[x.i * 3] + x.v * row0[x.j * 3]) >> 4) * weight) >> 16;
                };
                *dst++ = static_cast<unsigned char>((one(y.i, y.u) + one(y.j, y.v) + 2) >> 2);
            }
    return out;
}

inline Bytes prepare(const Bytes &jpeg, const FrontRectifier *camera = nullptr) {
    std::unique_ptr<void, decltype(&tjDestroy)> decoder(tjInitDecompress(), tjDestroy);
    int width = 0, height = 0, sampling = 0, color = 0;
    if (!decoder ||
        tjDecompressHeader3(decoder.get(), jpeg.data(), jpeg.size(), &width, &height, &sampling, &color) ||
        width != 1920 || height != 1080)
        throw std::runtime_error("Invalid front JPEG");
    Bytes full(width * height * 3);
    if (tjDecompress2(decoder.get(), jpeg.data(), jpeg.size(), full.data(), width, 0, height, TJPF_RGB,
                      TJFLAG_ACCURATEDCT))
        throw std::runtime_error("JPEG decode failed");
    if (camera)
        full = camera->rectifiedSquare(full);
    return expand(expand(crop(full), 224, 224, 0), 243, 256, 6);
}
} // namespace retina
