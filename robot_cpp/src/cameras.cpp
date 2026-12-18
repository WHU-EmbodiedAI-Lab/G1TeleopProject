#include "g1/cameras.hpp"
#include "g1/jpeg_size.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <filesystem>
#include <mutex>
#include <shared_mutex>
#include <thread>
#include <turbojpeg.h>
#ifdef __linux__
#include <linux/videodev2.h>
#include <fcntl.h>
#include <unistd.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#endif
namespace g1 {
namespace {
using namespace std::chrono_literals;
std::pair<int, int> dimensions(const Bytes &b) {
    return jpeg_size(std::string_view(reinterpret_cast<const char *>(b.data()), b.size()));
}
struct Codec {
    tjhandle decoder = tjInitDecompress(), encoder = tjInitCompress();
    static constexpr int width = 848, height = 480;
    Bytes decoded, thumbnail, coarse;
    const uint8_t *pixels = nullptr;

    // Decode once per exposure even with simultaneous Mac, headset and recording clients.
    void decode(const Bytes &jpeg, int w, int h) {
        if (!((w == width && h == height) || (w == 1920 && h == 1080)))
            throw std::invalid_argument("invalid_front_frame");
        // Use a half-scale IDCT for the 1080p inference source. The model still gets the original.
        const int dw = w == width ? w : w / 2, dh = h == height ? h : h / 2;
        decoded.resize(dw * dh * 3);
        if (!decoder || !encoder ||
            tjDecompress2(decoder, jpeg.data(), jpeg.size(), decoded.data(), dw, 0, dh, TJPF_RGB,
                          TJFLAG_FASTDCT | TJFLAG_STOPONWARNING))
            throw std::invalid_argument("invalid_jpeg");
        pixels = decoded.data();
        if (dw == width)
            return;
        thumbnail.resize(width * height * 3);
        for (int y = 0; y < height; ++y)
            for (int x = 0; x < width; ++x)
                std::copy_n(decoded.data() + ((y * dh / height) * dw + x * dw / width) * 3, 3,
                            thumbnail.data() + (y * width + x) * 3);
        pixels = thumbnail.data();
    }

    // At the smallest budget, noise can exceed the cap even at JPEG quality 1.
    // Box-filter the entire view and replicate pixels to retain the on-wire dimensions.
    template <int N> const uint8_t *downsample() {
        static_assert(width % N == 0 && height % N == 0);
        coarse.resize(width * height * 3);
        for (int y = 0; y < height; y += N) {
            for (int x = 0; x < width; x += N) {
                const int start = (y * width + x) * 3;
                int sum[3]{};
                for (int row = 0; row < N; ++row)
                    for (int i = 0; i < N * 3; ++i)
                        sum[i % 3] += pixels[start + row * width * 3 + i];
                for (int row = 0; row < N; ++row)
                    for (int i = 0; i < N * 3; ++i)
                        coarse[start + row * width * 3 + i] = sum[i % 3] / (N * N);
            }
        }
        return coarse.data();
    }

    Bytes compress(const uint8_t *source, int quality, size_t budget, unsigned long &size) {
        unsigned char *encoded = nullptr;
        size = 0;
        int rc = tjCompress2(encoder, source, width, 0, height, TJPF_RGB, &encoded, &size,
                             TJSAMP_420, quality, TJFLAG_FASTDCT);
        std::unique_ptr<unsigned char, decltype(&tjFree)> data(encoded, tjFree);
        if (rc || !size)
            throw std::runtime_error("jpeg_encode_failed");
        return size <= budget ? Bytes(encoded, encoded + size) : Bytes{};
    }

    Bytes encode(const Bytes &jpeg, PreviewQuality profile, int &hint) {
        const size_t budget = preview_budget(profile);
        unsigned long size = 0;
        if (profile == PreviewQuality::legacy) {
            // Preserve the original 10 fps path for recording and older clients.
            if (pixels == decoded.data() && jpeg.size() <= budget &&
                jpeg[jpeg.size() - 2] == 0xff && jpeg.back() == 0xd9)
                return jpeg;
            for (int q : {55, 35, 20, 10, 4}) {
                auto result = compress(pixels, q, budget, size);
                if (!result.empty())
                    return result;
            }
        } else {
            // Start close to the last successful setting. Keep more headroom at
            // the smaller budgets, where JPEG overhead dominates the actual image.
            const int ceiling = profile == PreviewQuality::detail ? 80 :
                                profile == PreviewQuality::balanced ? 55 : 32;
            int q = hint > 0 ? std::min(hint, ceiling) : ceiling;
            for (int attempt = 0; attempt < 2; ++attempt) {
                auto result = compress(pixels, q, budget, size);
                if (!result.empty()) {
                    hint = size < budget * 4 / 5 ? q + std::clamp(q / 8, 1, 4) : q;
                    return result;
                }
                if (q == 1)
                    break;
                constexpr size_t baseline = 6 * 1024;
                const auto margin = profile == PreviewQuality::detail ? .85 : .70;
                q = std::max(1, int(q * margin * (budget - baseline) / (size - baseline)));
            }
            hint = q;
        }
        const int fallback_quality = profile == PreviewQuality::smooth ? 5 :
                                     profile == PreviewQuality::detail ? 24 : 12;
        auto result = compress(downsample<4>(), fallback_quality, budget, size);
        if (!result.empty())
            return result;
        return compress(downsample<16>(), 4, budget, size);
    }

    ~Codec() {
        if (decoder)
            tjDestroy(decoder);
        if (encoder)
            tjDestroy(encoder);
    }
};
struct PreviewSlot {
    std::mutex mu;
    Image image;
    PreviewQuality profile;
    PreviewCadence cadence;
    int hint = 0;
    explicit PreviewSlot(PreviewQuality quality) : profile(quality) {}
    double requested = -INFINITY;
    double standard_requested = -INFINITY;
    double fast_requested = -INFINITY;
    Image demand(int fps = 10) {
        std::lock_guard<std::mutex> hold(mu);
        requested = monotonic();
        if (fps == 30)
            standard_requested = requested;
        if (fps == 60)
            fast_requested = requested;
        return fresh(requested, image.stamp, .15) ? image : Image{};
    }
    int fps() {
        std::lock_guard<std::mutex> hold(mu);
        auto now = monotonic();
        if (!fresh(now, requested, .4))
            return 0;
        if (fresh(now, fast_requested, .4))
            return 60;
        return fresh(now, standard_requested, .4) ? 30 : 10;
    }
    void set(Bytes b, double t) {
        auto jpeg = std::make_shared<const Bytes>(std::move(b));
        std::lock_guard<std::mutex> hold(mu);
        image = {t, std::move(jpeg)};
    }
    bool due(double stamp, double source_rate) {
        return cadence.due(stamp, source_rate, fps());
    }
};
#ifdef __linux__
std::string usb_path(const std::string &requested, const std::string &port) {
    if (requested != "auto")
        return requested;
    const std::string suffix = "-usb-0:" + port + ":1.0-video-index0";
    std::string found;
    for (auto &entry : std::filesystem::directory_iterator("/dev/v4l/by-path")) {
        auto path = entry.path().string();
        if (path.size() >= suffix.size() &&
            path.compare(path.size() - suffix.size(), suffix.size(), suffix) == 0) {
            if (!found.empty())
                throw std::runtime_error("ambiguous_usb_camera");
            found = path;
        }
    }
    if (found.empty())
        throw std::runtime_error("camera_offline");
    return found;
}
// A single V4L2 owner per camera; never change format while multiple clients view it.
struct Video {
    int fd = -1;
    v4l2_format original{};
    v4l2_streamparm rate{};
    double source_rate = 0;
    std::vector<std::pair<void *, size_t>> maps;
    bool save = false, stream = false;
    int request(unsigned long id, void *arg) {
        int rc;
        do {
            rc = ioctl(fd, id, arg);
        } while (rc < 0 && errno == EINTR);
        return rc;
    }
    void call(unsigned long id, void *arg) {
        if (request(id, arg) < 0)
            throw std::runtime_error("v4l2_capture");
    }
    void select_rate(const v4l2_pix_format &pix, unsigned ceiling) {
        // Ask the driver about this exact MJPEG mode. Retain rational rates
        // (e.g. 60000/1001) and verify what the device actually negotiated.
        auto fps = [](v4l2_fract interval) {
            return interval.numerator ? double(interval.denominator) / interval.numerator : 0.;
        };
        v4l2_frmivalenum entry{};
        entry.pixel_format = pix.pixelformat;
        entry.width = pix.width;
        entry.height = pix.height;
        v4l2_fract best{};
        for (; request(VIDIOC_ENUM_FRAMEINTERVALS, &entry) == 0; ++entry.index) {
            if (entry.type != V4L2_FRMIVAL_TYPE_DISCRETE)
                break;
            const double candidate = fps(entry.discrete);
            if (candidate <= ceiling + .01 && candidate > fps(best))
                best = entry.discrete;
        }
        // Drivers with continuous intervals or no enumeration can round S_PARM.
        if (!best.numerator)
            best = {1, ceiling};
        for (auto interval : {best, v4l2_fract{1, 30}, v4l2_fract{1, 10}}) {
            if (fps(interval) > ceiling + .01)
                continue;
            auto r = rate;
            r.parm.capture.timeperframe = interval;
            if (request(VIDIOC_S_PARM, &r) < 0)
                continue;
            call(VIDIOC_G_PARM, &r);
            source_rate = fps(r.parm.capture.timeperframe);
            if (source_rate > 0 && source_rate <= ceiling + .01)
                return;
        }
        // Some fixed-rate cameras reject S_PARM even for their native rate.
        auto r = rate;
        call(VIDIOC_G_PARM, &r);
        source_rate = fps(r.parm.capture.timeperframe);
        if (source_rate > 0 && source_rate <= 60.01)
            return;
        throw std::runtime_error("camera_frame_rate");
    }
    void open(const std::string &source, unsigned ceiling) {
        fd = ::open(source.c_str(), O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0)
            throw std::runtime_error("camera_offline");
        original.type = rate.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        call(VIDIOC_G_FMT, &original);
        call(VIDIOC_G_PARM, &rate);
        auto fmt = original;
        auto &pix = fmt.fmt.pix;
        pix.width = 1920;
        pix.height = 1080;
        pix.pixelformat = V4L2_PIX_FMT_MJPEG;
        call(VIDIOC_S_FMT, &fmt);
        save = true;
        if (pix.width != 1920 || pix.height != 1080 || pix.pixelformat != V4L2_PIX_FMT_MJPEG)
            throw std::runtime_error("camera_format");
        select_rate(pix, ceiling);
        v4l2_requestbuffers req{};
        req.type = fmt.type;
        req.memory = V4L2_MEMORY_MMAP;
        req.count = 3;
        call(VIDIOC_REQBUFS, &req);
        if (!req.count)
            throw std::runtime_error("camera_buffers");
        for (unsigned i = 0; i < req.count; i++) {
            v4l2_buffer b{};
            b.type = req.type;
            b.memory = req.memory;
            b.index = i;
            call(VIDIOC_QUERYBUF, &b);
            auto addr = mmap(nullptr, b.length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, b.m.offset);
            if (addr == MAP_FAILED)
                throw std::runtime_error("camera_mmap");
            maps.emplace_back(addr, b.length);
            call(VIDIOC_QBUF, &b);
        }
        call(VIDIOC_STREAMON, &fmt.type);
        stream = true;
    }
    Bytes read(double &stamp) {
        pollfd p{fd, POLLIN, 0};
        const auto rc = ::poll(&p, 1, 300);
        if (rc == 0 || (rc < 0 && errno == EINTR))
            return {};
        if (rc < 0 || (p.revents & (POLLERR | POLLNVAL | POLLHUP)))
            throw std::runtime_error("camera_disconnected");
        // Return every valid exposure to the rolling recorder. The separate
        // preview worker may skip superseded frames, never the recorder.
        Bytes out;
        v4l2_buffer b{};
        b.type = original.type;
        b.memory = V4L2_MEMORY_MMAP;
        if (request(VIDIOC_DQBUF, &b) < 0) {
            if (errno == EAGAIN)
                return {};
            throw std::runtime_error("v4l2_capture");
        }
        auto [addr, len] = maps.at(b.index);
        if (!(b.flags & V4L2_BUF_FLAG_ERROR) && b.bytesused && b.bytesused <= len && b.bytesused <= 5000000) {
            stamp = monotonic();
            if ((b.flags & V4L2_BUF_FLAG_TIMESTAMP_MASK) == V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC)
                stamp = double(b.timestamp.tv_sec) + 1e-6 * b.timestamp.tv_usec;
            auto ptr = static_cast<const uint8_t *>(addr);
            out.assign(ptr, ptr + b.bytesused);
        }
        call(VIDIOC_QBUF, &b);
        return out;
    }
    ~Video() {
        if (stream)
            ioctl(fd, VIDIOC_STREAMOFF, &original.type);
        for (auto &m : maps)
            munmap(m.first, m.second);
        if (save) {
            v4l2_requestbuffers req{};
            req.type = original.type;
            req.memory = V4L2_MEMORY_MMAP;
            ioctl(fd, VIDIOC_REQBUFS, &req);
            ioctl(fd, VIDIOC_S_FMT, &original);
            ioctl(fd, VIDIOC_S_PARM, &rate);
        }
        if (fd >= 0)
            ::close(fd);
    }
};
#endif
} // namespace
bool PreviewCadence::due(double stamp, double source_rate, int target) {
    if (rate_ != target) {
        rate_ = target;
        next_ = stamp;
    }
    if (rate_ <= 0)
        return false;
    if (rate_ + .1 >= source_rate)
        return true;
    // Advance on the original time grid. Small USB jitter should not halve
    // the rate and a long interruption should not trigger a catch-up burst.
    if (stamp + .003 < next_)
        return false;
    const double period = 1. / rate_;
    next_ = (next_ + period < stamp ? stamp : next_) + period;
    return true;
}
Bytes resized_preview(const Bytes &b, PreviewQuality profile) {
    if (!preview_budget(profile))
        throw std::invalid_argument("invalid_preview_quality");
    const auto [w, h] = dimensions(b);
    thread_local Codec codec;
    codec.decode(b, w, h);
    int hint = 0;
    return codec.encode(b, profile, hint);
}
Bytes resized_preview(const Bytes &b) {
    return resized_preview(b, PreviewQuality::legacy);
}
struct Cameras::Impl {
    // Per-device capture and encoding. The only shared data between these
    // workers is a single immutable raw JPEG, never a backlog.
    struct Lane {
        std::string name, port;
        std::mutex mu;
        std::condition_variable changed;
        Image full;
        double source_rate = 0;
        PreviewSlot previews[4] = {PreviewSlot(PreviewQuality::legacy), PreviewSlot(PreviewQuality::smooth),
                                   PreviewSlot(PreviewQuality::balanced), PreviewSlot(PreviewQuality::detail)};
        std::thread capture, encoder;
        Lane(std::string n, std::string p) : name(std::move(n)), port(std::move(p)) {}

        Image get() {
            std::lock_guard<std::mutex> hold(mu);
            return fresh(monotonic(), full.stamp, .15) ? full : Image{};
        }
    };
    Lane lanes[3] = {{"front", "3.4"}, {"left", "2.1.2"}, {"right", "2.1.4"}};
    std::atomic<bool> running{true};
    std::shared_mutex observer_mu;
    Observer observer;

    explicit Impl(const Json &c) {
#ifdef __linux__
        try {
            for (auto &lane : lanes) {
                auto path = c.at("devices").value(lane.name, "auto");
                lane.encoder = std::thread([this, &lane] { encode(lane); });
                lane.capture = std::thread([this, &lane, path] { usb(lane, path); });
            }
        } catch (...) {
            shutdown();
            throw;
        }
#else
        (void)c;
#endif
    }
#ifdef __linux__
    void usb(Lane &lane, const std::string &path) {
        // Prefer the full camera rate. A crowded hub can reject STREAMON or
        // stop delivering frames at that rate. Retry that lane independently.
        unsigned ceiling = 60;
        double previous = -INFINITY;
        while (running) {
            Video camera;
            try {
                camera.open(usb_path(path, lane.port), ceiling);
                double last_frame = monotonic();
                while (running) {
                    double stamp = 0;
                    auto b = camera.read(stamp);
                    const auto now = monotonic();
                    if (now - last_frame > 1.)
                        throw std::runtime_error("camera_stalled");
                    if (b.empty() || stamp <= previous || !fresh(now, stamp, .15))
                        continue;
                    try {
                        if (dimensions(b) != std::make_pair(1920, 1080))
                            continue;
                    } catch (const std::invalid_argument &) {
                        continue;
                    }
                    last_frame = now;
                    previous = stamp;
                    Image image{stamp, std::make_shared<const Bytes>(std::move(b))};
                    {
                        std::lock_guard<std::mutex> hold(lane.mu);
                        lane.full = image;
                        lane.source_rate = camera.source_rate;
                    }
                    lane.changed.notify_one();
                    // Deliver outside all frame locks. No JPEG encoding, I/O
                    // or network work belongs in the callback.
                    try {
                        std::shared_lock<std::shared_mutex> hold(observer_mu);
                        if (observer)
                            observer(lane.name, image);
                    } catch (...) {
                        // A recorder failure must not interrupt capture or VLA.
                    }
                }
            } catch (...) {
                if (camera.fd < 0)
                    ceiling = 60;
                else
                    ceiling = ceiling > 30 ? 30 : 10;
                if (running)
                    std::this_thread::sleep_for(300ms);
            }
        }
    }
    void encode(Lane &lane) {
        Codec codec;
        double previous = -INFINITY;
        for (;;) {
            std::unique_lock<std::mutex> hold(lane.mu);
            lane.changed.wait(hold, [&] { return !running || lane.full.stamp > previous; });
            if (!running)
                return;
            const auto frame = lane.full;
            const auto rate = lane.source_rate;
            previous = frame.stamp;
            hold.unlock();
            if (!frame.jpeg || !fresh(monotonic(), frame.stamp, .15))
                continue;
            try {
                bool decoded = false;
                for (auto &slot : lane.previews) {
                    if (!slot.due(frame.stamp, rate))
                        continue;
                    if (!decoded) {
                        codec.decode(*frame.jpeg, 1920, 1080);
                        decoded = true;
                    }
                    auto thumbnail = codec.encode(*frame.jpeg, slot.profile, slot.hint);
                    if (!thumbnail.empty())
                        slot.set(std::move(thumbnail), frame.stamp);
                }
            } catch (...) {
                // A damaged frame cannot stop the other profiles or raw capture.
            }
        }
    }
#endif
    void shutdown() {
        running = false;
        for (auto &lane : lanes) {
            std::lock_guard<std::mutex> hold(lane.mu);
            lane.changed.notify_one();
        }
        for (auto &lane : lanes) {
            if (lane.capture.joinable())
                lane.capture.join();
            if (lane.encoder.joinable())
                lane.encoder.join();
        }
    }
    ~Impl() { shutdown(); }
};
Cameras::Cameras(const Json &c) : impl(std::make_unique<Impl>(c)) {}
Cameras::~Cameras() = default;
void Cameras::on_image(Observer callback) {
    std::unique_lock<std::shared_mutex> hold(impl->observer_mu);
    impl->observer = std::move(callback);
}
Image Cameras::get(const std::string &name) {
    if (name == "full")
        return impl->lanes[0].get();
    if (name == "left_full")
        return impl->lanes[1].get();
    if (name == "right_full")
        return impl->lanes[2].get();
    return preview(name, 10, PreviewQuality::legacy);
}
Image Cameras::preview(const std::string &name, int fps, PreviewQuality quality) {
    if (fps != 10 && fps != 30 && fps != 60)
        return {};
    if (quality == PreviewQuality::legacy && fps != 10)
        return {};
    for (auto &lane : impl->lanes)
        if (name == lane.name)
            for (auto &slot : lane.previews)
                if (slot.profile == quality)
                    return slot.demand(fps);
    return {};
}
} // namespace g1
