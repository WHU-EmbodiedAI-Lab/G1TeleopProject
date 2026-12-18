#include "g1/cameras.hpp"
#include "g1/jpeg_size.hpp"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <fstream>
#include <iostream>
#include <random>
#include <turbojpeg.h>

using namespace g1;
namespace {
Bytes source(int w, int h, bool noise) {
    std::mt19937 rng(42);
    Bytes rgb(w * h * 3, 128);
    if (noise)
        for (auto &v : rgb)
            v = static_cast<unsigned char>(rng());
    auto encoder = tjInitCompress();
    unsigned char *data = nullptr;
    unsigned long size = 0;
    assert(encoder && tjCompress2(encoder, rgb.data(), w, 0, h, TJPF_RGB, &data, &size,
                                  TJSAMP_420, 90, TJFLAG_FASTDCT) == 0);
    Bytes output(data, data + size);
    tjFree(data);
    tjDestroy(encoder);
    return output;
}
size_t check_profile(const Bytes &jpeg, PreviewQuality profile) {
    const auto preview = resized_preview(jpeg, profile);
    std::cout << " " << preview.size();
    assert(!preview.empty() && preview.size() <= preview_budget(profile));
    assert(preview[preview.size() - 2] == 0xff && preview.back() == 0xd9);
    assert(jpeg_size({reinterpret_cast<const char *>(preview.data()), preview.size()}) ==
           std::make_pair(848, 480));
    auto decoder = tjInitDecompress();
    Bytes pixels(848 * 480 * 3);
    assert(decoder && tjDecompress2(decoder, preview.data(), preview.size(), pixels.data(),
                                    848, 0, 480, TJPF_RGB, TJFLAG_STOPONWARNING) == 0);
    tjDestroy(decoder);
    return preview.size();
}
void check(const Bytes &jpeg) {
    std::cout << jpeg.size() << " ->";
    for (auto profile : {PreviewQuality::legacy, PreviewQuality::smooth, PreviewQuality::balanced,
                         PreviewQuality::detail})
        check_profile(jpeg, profile);
    std::cout << " bytes (legacy, smooth, balanced, detail)\n";
}
void check_cadence() {
    for (int target : {10, 30, 60}) {
        for (double source : {29.97, 30., 50., 59.94, 60.}) {
            PreviewCadence cadence;
            int sent = 0;
            // Ten seconds of exposure timestamps, with up to 2 ms of jitter.
            for (int i = 0; i < source * 10; ++i)
                if (cadence.due(i / source + .002 * std::sin(i * .4), source, target))
                    ++sent;
            assert(std::abs(sent - 10 * std::min<double>(source, target)) <= 2);
        }
    }
    PreviewCadence cadence;
    assert(!cadence.due(0, 60, 0));
    assert(cadence.due(.1, 60, 10));
    assert(!cadence.due(.117, 60, 10));
    assert(cadence.due(.134, 60, 30));
    assert(cadence.due(1., 60, 30));
    assert(!cadence.due(1.017, 60, 30));
    assert(cadence.due(1.034, 60, 60));
}
} // namespace
int main(int argc, char **argv) {
    check_cadence();
    for (bool noise : {false, true}) {
        check(source(848, 480, noise));
        check(source(1920, 1080, noise));
    }
    auto padded = source(848, 480, false);
    static_assert(preview_max_bytes == 24 * 1024);
    assert(resized_preview(padded) == padded);
    // Small frames fit all budgets. Do not bypass manual JPEG quality on those frames.
    const auto smooth = resized_preview(padded, PreviewQuality::smooth);
    const auto balanced = resized_preview(padded, PreviewQuality::balanced);
    const auto detail = resized_preview(padded, PreviewQuality::detail);
    assert(smooth != balanced && balanced != detail && smooth != detail);
    padded.resize(padded.size() + 64, 0);
    check(padded);
    auto truncated = source(848, 480, false);
    truncated.resize(truncated.size() / 2);
    for (const auto &bad : {Bytes{}, truncated, source(320, 180, false)}) {
        for (auto profile : {PreviewQuality::legacy, PreviewQuality::smooth, PreviewQuality::balanced,
                             PreviewQuality::detail}) {
            try {
                resized_preview(bad, profile);
                assert(false);
            } catch (const std::invalid_argument &) {
            }
        }
    }
    for (int i = 1; i < argc; ++i) {
        std::ifstream image(argv[i], std::ios::binary);
        check(Bytes(std::istreambuf_iterator<char>(image), {}));
    }
}
