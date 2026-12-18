// Optional PC2 D435(i) publisher. One RealSense pipeline feeds the existing
// JPEG and calibrated G1D2 SUB clients. No request/response control channel.
#include <nlohmann/json.hpp>
#include <turbojpeg.h>
#include <zmq.h>
#ifdef G1_WITH_REALSENSE
#include <librealsense2/rs.hpp>
#endif
#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <limits>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using Json = nlohmann::json;
using Bytes = std::vector<std::uint8_t>;
using Point = std::array<float, 3>;
using Clock = std::chrono::steady_clock;

void check(bool ok, const char *error) {
    if (!ok)
        throw std::runtime_error(error);
}
class Jpeg {
    tjhandle codec = tjInitCompress();

  public:
    Jpeg() { check(codec != nullptr, "cannot create JPEG compressor"); }
    Jpeg(const Jpeg &) = delete;
    ~Jpeg() { tjDestroy(codec); }
    Bytes encode(const std::uint8_t *bgr, int w, int h, int stride, int quality) {
        unsigned char *out = nullptr;
        unsigned long length = 0;
        int rc = tjCompress2(codec, bgr, w, stride, h, TJPF_BGR, &out, &length, TJSAMP_422, quality,
                             TJFLAG_FASTDCT);
        std::unique_ptr<unsigned char, decltype(&tjFree)> owned(out, tjFree);
        check(!rc && out && length > 0, "JPEG encoding failed");
        return Bytes(out, out + length);
    }
};
void little_u32(Bytes &buffer, std::uint32_t x) {
    for (int i = 0; i < 4; ++i)
        buffer.push_back(static_cast<std::uint8_t>(x >> (i * 8)));
}
void little_float(Bytes &buffer, float x) {
    static_assert(sizeof(float) == 4 && std::numeric_limits<float>::is_iec559, "float32 required");
    std::uint32_t bits;
    std::memcpy(&bits, &x, 4);
    little_u32(buffer, bits);
}

// Raw Z16, not RGB-aligned depth. SDK vertices use the same optical frame.
// Keep every fourth row and column, just like visualizer_depth.submit.
template <typename GetPoint>
Bytes depth_packet(Json metadata, const std::uint8_t *z16, int stride, const Bytes &paired, GetPoint point) {
    const int w = metadata.at("width"), h = metadata.at("height");
    check(w > 0 && h > 0 && w <= 4096 && h <= 4096 && stride >= 2 * w && z16, "invalid depth geometry");
    const double scale = metadata.at("scale");
    check(std::isfinite(scale) && scale > 0, "invalid depth scale");
    Bytes cloud;
    cloud.reserve(((w + 3) / 4) * ((h + 3) / 4) * 12);
    for (int y = 0; y < h; y += 4)
        for (int x = 0; x < w; x += 4) {
            const Point p = point(y * w + x);
            if (!std::isfinite(p[0]) || !std::isfinite(p[1]) || !(p[2] >= .15f && p[2] <= 6.f))
                continue;
            for (float f : p)
                little_float(cloud, f);
        }
    metadata["frame"] = "d435_depth_optical_frame";
    metadata["calibration"] = "RealSense factory / SDK deprojection";
    metadata["version"] = paired.empty() ? 1 : 2;
    metadata["points"] = cloud.size() / 12;
    if (!paired.empty())
        metadata["rgb_bytes"] = paired.size();
    const auto header = metadata.dump();
    check(header.size() <= 65536, "depth metadata too large");
    Bytes result;
    result.reserve(8 + header.size() + w * h * 2 + cloud.size() + paired.size());
    for (char c : std::string(paired.empty() ? "G1D1" : "G1D2"))
        result.push_back(c);
    little_u32(result, static_cast<std::uint32_t>(header.size()));
    result.insert(result.end(), header.begin(), header.end());
    for (int y = 0; y < h; ++y)
        result.insert(result.end(), z16 + y * stride, z16 + y * stride + 2 * w);
    result.insert(result.end(), cloud.begin(), cloud.end());
    result.insert(result.end(), paired.begin(), paired.end());
    return result;
}

int fixture(const std::string &dir) {
    // Synthetic pixels for an offline wire-format test, never published.
    Jpeg encoder;
    const int w = 8, h = 8, pitch = w * 2 + 4;
    Bytes bgr(w * h * 3, 127), z16(h * pitch, 0);
    for (int i = 0; i < h; ++i)
        for (int j = 0; j < w; ++j)
            z16[i * pitch + 2 * j] = static_cast<std::uint8_t>(w * i + j);
    Bytes paired = encoder.encode(bgr.data(), w, h, w * 3, 85);
    Json meta = {{"width", w}, {"height", h}, {"scale", .001}, {"seq", 1}, {"serial", "offline"}};
    auto packet = depth_packet(meta, z16.data(), pitch, paired, [&](int idx) -> Point {
        return {0, 0, idx == 0 ? .1f : idx == 4 ? 6.1f : idx == w * 4 ? .15f : 6.f};
    });
    std::uint32_t count = 0;
    for (int i = 0; i < 4; ++i)
        count |= std::uint32_t(packet.at(i + 4)) << (8 * i);
    const auto parsed = Json::parse(packet.begin() + 8, packet.begin() + 8 + count);
    check(parsed.at("points") == 2 && parsed.at("rgb_bytes") == paired.size(), "depth metadata mismatch");
    check(packet.size() == 8 + count + w * h * 2 + 24 + paired.size() && packet[8 + count + 2 * w] == w &&
              std::equal(paired.rbegin(), paired.rend(), packet.rbegin()),
          "G1D2 data layout mismatch");
    if (!dir.empty()) {
        std::ofstream file(dir + "/fixture.g1d2", std::ios::binary);
        file.write(reinterpret_cast<const char *>(packet.data()), packet.size());
        check(file.good(), "cannot write offline test packet");
    }
    std::cout << "G1D2 depth, stride, XYZ decimation and paired JPEG checks passed\n";
    return 0;
}

#ifdef G1_WITH_REALSENSE
volatile std::sig_atomic_t stopping = 0;
void stop(int) { stopping = 1; }
std::string env(const char *key, const char *fallback) {
    auto *value = std::getenv(key);
    return value && *value ? value : fallback;
}
class Publisher {
    std::unique_ptr<void, decltype(&zmq_close)> socket;

  public:
    Publisher(void *context, const std::string &endpoint) : socket(zmq_socket(context, ZMQ_PUB), zmq_close) {
        int one = 1, zero = 0;
        check(socket && zmq_setsockopt(socket.get(), ZMQ_LINGER, &zero, sizeof zero) == 0 &&
                  zmq_setsockopt(socket.get(), ZMQ_SNDHWM, &one, sizeof one) == 0 &&
                  zmq_bind(socket.get(), endpoint.c_str()) == 0,
              "camera publisher bind failed");
    }
    void send(const Bytes &data) {
        if (zmq_send(socket.get(), data.data(), data.size(), ZMQ_DONTWAIT) < 0 && zmq_errno() != EAGAIN &&
            zmq_errno() != EINTR)
            throw std::runtime_error("camera publish failed");
    }
};
std::string normalized(const char *name) {
    std::string result(name);
    for (auto &c : result) {
        if (c == ' ')
            c = '_';
        if (c >= 'A' && c <= 'Z')
            c = static_cast<char>(c - 'A' + 'a');
    }
    return result;
}
Json intrinsics(const rs2::stream_profile &profile) {
    const auto i = profile.as<rs2::video_stream_profile>().get_intrinsics();
    return {{"width", i.width},
            {"height", i.height},
            {"fx", i.fx},
            {"fy", i.fy},
            {"cx", i.ppx},
            {"cy", i.ppy},
            {"distortion", std::vector<float>(i.coeffs, i.coeffs + 5)},
            {"model", normalized(rs2_distortion_to_string(i.model))}};
}
std::string domain(const rs2::frame &frame) {
    return "timestamp_domain." +
           normalized(rs2_timestamp_domain_to_string(frame.get_frame_timestamp_domain()));
}
Bytes encode_depth(const rs2::depth_frame &depth, const rs2::video_frame &rgb, rs2::pointcloud &cloud,
                   Jpeg &jpeg, const std::string &serial, std::uint64_t sequence) {
    const auto intr = intrinsics(depth.get_profile());
    Json meta = {{"seq", sequence},
                 {"width", depth.get_width()},
                 {"height", depth.get_height()},
                 {"scale", depth.get_units()},
                 {"serial", serial},
                 {"depth_time_ms", depth.get_timestamp()},
                 {"time_domain", domain(depth)},
                 {"intrinsic", {intr.at("fx"), intr.at("fy"), intr.at("cx"), intr.at("cy")}},
                 {"distortion", intr.at("distortion")}};
    Bytes paired;
    if (rgb) {
        paired = jpeg.encode(static_cast<const std::uint8_t *>(rgb.get_data()), rgb.get_width(),
                             rgb.get_height(), rgb.get_stride_in_bytes(), 85);
        const auto e = depth.get_profile().get_extrinsics_to(rgb.get_profile());
        meta["rgb_time_ms"] = rgb.get_timestamp();
        meta["rgb_time_domain"] = domain(rgb);
        meta["camera_calibration"] = {
            {"depth", intr},
            {"rgb", intrinsics(rgb.get_profile())},
            {"depth_to_rgb",
             {{"rotation_column_major", std::vector<float>(e.rotation, e.rotation + 9)},
              {"translation_m", std::vector<float>(e.translation, e.translation + 3)}}}};
    }
    auto vertices = cloud.calculate(depth);
    check(vertices.size() == static_cast<std::size_t>(depth.get_width() * depth.get_height()),
          "point count mismatch");
    const auto *xyz = vertices.get_vertices();
    return depth_packet(std::move(meta), static_cast<const std::uint8_t *>(depth.get_data()),
                        depth.get_stride_in_bytes(), paired,
                        [&](int idx) -> Point { return {xyz[idx].x, xyz[idx].y, xyz[idx].z}; });
}
int live(int argc, char **argv) {
    std::string rgb = env("G1_RGB_BIND", "tcp://127.0.0.1:55555");
    std::string depth = env("G1_DEPTH_BIND", "tcp://127.0.0.1:55556");
    std::string serial = env("G1_REALSENSE_SERIAL", "");
    bool depth_enabled = true;
    for (int i = 1; i < argc; ++i) {
        const std::string flag = argv[i];
        if (flag == "--rgb-only") {
            depth_enabled = false;
            continue;
        }
        if (++i == argc)
            throw std::invalid_argument("missing camera option value");
        if (flag == "--rgb-bind")
            rgb = argv[i];
        else if (flag == "--depth-bind")
            depth = argv[i];
        else if (flag == "--serial")
            serial = argv[i];
        else
            throw std::invalid_argument("unknown camera option");
    }
    std::signal(SIGTERM, stop);
    std::signal(SIGINT, stop);
    std::unique_ptr<void, decltype(&zmq_ctx_term)> context(zmq_ctx_new(), zmq_ctx_term);
    check(context != nullptr, "cannot create ZeroMQ context");
    Publisher colors(context.get(), rgb);
    std::unique_ptr<Publisher> depths;
    if (depth_enabled)
        depths = std::make_unique<Publisher>(context.get(), depth);
    rs2::config cfg;
    if (!serial.empty())
        cfg.enable_device(serial);
    cfg.enable_stream(RS2_STREAM_COLOR, 848, 480, RS2_FORMAT_BGR8, 30);
    if (depth_enabled)
        cfg.enable_stream(RS2_STREAM_DEPTH, 848, 480, RS2_FORMAT_Z16, 30);
    rs2::pipeline camera;
    auto profile = camera.start(cfg);
    serial = profile.get_device().get_info(RS2_CAMERA_INFO_SERIAL_NUMBER);
    rs2::pointcloud cloud;
    Jpeg jpeg;
    auto next = Clock::now();
    std::uint64_t seq = 0;
    while (!stopping) {
        auto frames = camera.wait_for_frames(3000);
        auto color = frames.get_color_frame();
        if (color)
            colors.send(jpeg.encode(static_cast<const std::uint8_t *>(color.get_data()), color.get_width(),
                                    color.get_height(), color.get_stride_in_bytes(), 85));
        if (!depths || Clock::now() < next)
            continue;
        auto depth_frame = frames.get_depth_frame();
        if (!depth_frame)
            continue;
        next = Clock::now() + std::chrono::milliseconds(200);
        try {
            depths->send(encode_depth(depth_frame, color, cloud, jpeg, serial, ++seq));
        } catch (const std::exception &e) {
            std::cerr << "depth export: " << e.what() << '\n';
        }
    }
    camera.stop();
    return 0;
}
#endif
} // namespace

int main(int argc, char **argv) {
    try {
        if (argc == 2 && std::string(argv[1]) == "--self-test")
            return fixture("");
        if (argc == 3 && std::string(argv[1]) == "--fixture")
            return fixture(argv[2]);
        if (argc == 2 && std::string(argv[1]) == "--help") {
            std::cout << "g1_teleimager [--serial SERIAL] [--rgb-bind URI] [--depth-bind URI] [--rgb-only]\n"
                         "g1_teleimager --self-test | --fixture EXISTING_DIR\n";
            return 0;
        }
#ifdef G1_WITH_REALSENSE
        return live(argc, argv);
#else
        throw std::runtime_error("compiled without RealSense support");
#endif
    } catch (const std::exception &e) {
        std::cerr << "g1_teleimager: " << e.what() << '\n';
        return 1;
    }
}
