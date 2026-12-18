#include "legacy.hpp"
#include "zsocket.hpp"
#include <algorithm>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <fcntl.h>
#include <map>
#include <mutex>
#include <regex>
#include <sys/utsname.h>
#include <thread>
#include <unistd.h>
#ifdef G1_WITH_DDS
#include <dds/dds.hpp>
#include <unitree/idl/hg/LowState_.hpp>
#include <unitree/idl/go2/MotorStates_.hpp>
#if __has_include(<unitree/idl/ros2/PointCloud2_.hpp>)
#include <unitree/idl/ros2/PointCloud2_.hpp>
#define G1_LEGACY_DDS_CLOUD 1
#endif
#endif
#ifdef G1_LEGACY_ROS1
#include <ros/ros.h>
#include <sensor_msgs/PointCloud2.h>
#endif

namespace g1::legacy {
Frame cameraFrame(const string &stream, const string &packet) {
    if (stream == "rgb") {
        if (packet.size() < 4 || packet.compare(0, 2, "\xff\xd8") ||
            packet.compare(packet.size() - 2, 2, "\xff\xd9"))
            throw Error(400, "incomplete head JPEG");
        return {Json{{"encoding", "jpeg"}}, packet};
    }
    if (packet.size() < 8 || (packet.compare(0, 4, "G1D1") && packet.compare(0, 4, "G1D2")))
        throw Error(400, "unknown TeleImager depth packet");
    size_t length = 0;
    for (int i = 3; i >= 0; --i)
        length = (length << 8) + static_cast<unsigned char>(packet[4 + i]);
    if (!length || length > 65536 || 8 + length > packet.size())
        throw Error(400, "invalid depth header length");
    auto row = Json::parse(packet.substr(8, length));
    auto size = [&](const string &field) {
        const auto &value = row.at(field);
        if (!value.is_number_unsigned() || value.get<uint64_t>() > packet.size())
            throw Error(400, "invalid depth dimensions");
        return value.get<size_t>();
    };
    const auto w = size("width"), h = size("height"), points = size("points"),
               rgb = row.contains("rgb_bytes") ? size("rgb_bytes") : 0;
    auto scale = row.at("scale").get<double>();
    if (!w || !h || !std::isfinite(scale) || !(scale > 0) || w > packet.size() / h / 2)
        throw Error(400, "invalid depth geometry");
    const auto offset = 8 + length, n = w * h * 2;
    if (packet.size() != offset + n + points * 12 + rgb ||
        (rgb && (rgb < 2 || packet.compare(packet.size() - rgb, 2, "\xff\xd8"))))
        throw Error(400, "invalid depth, cloud, or paired JPEG length");
    row.update({{"encoding", "Z16_LE"}, {"depth_bytes", n}, {"paired_rgb_bytes", rgb}});
    return {row, packet.substr(offset, n) + packet.substr(packet.size() - rgb)};
}

namespace {
Json inventory(const Json &cfg) {
    struct utsname u{};
    uname(&u);
    Json body = Json::array();
    for (const string side : {"left_", "right_"})
        for (const string joint : {"hip_pitch", "hip_roll", "hip_yaw", "knee", "ankle_pitch", "ankle_roll"})
            body.push_back(side + joint);
    for (auto j : {"waist_yaw", "waist_roll", "waist_pitch"})
        body.push_back(j);
    for (const string side : {"left_", "right_"})
        for (const string joint : {"shoulder_pitch", "shoulder_roll", "shoulder_yaw", "elbow", "wrist_roll",
                                   "wrist_pitch", "wrist_yaw"})
            body.push_back(side + joint);
    Json out = {{"configured", cfg.value("hardware", Json::object())},
                {"hostname", u.nodename},
                {"kernel", u.release},
                {"machine", u.machine},
                {"python", nullptr},
                {"package_versions", Json::object()},
                {"body_joint_order_0_to_28", body},
                {"hand_motor_order",
                 {"thumb_metacarpal", "thumb_proximal", "index_proximal", "middle_proximal", "ring_proximal",
                  "pinky_proximal"}},
                {"dds_interface", cfg.value("dds_interface", "br0")},
                {"dds_domain", cfg.value("dds_domain", 0)},
                {"body_max_hz", cfg.value("body_max_hz", 50.0)},
                {"usb_devices", Json::array()},
                {"pc2_model", nullptr},
                {"pc2_serial", nullptr},
                {"git_revision", nullptr}};
    int major, minor, patch;
    zmq_version(&major, &minor, &patch);
    out["package_versions"]["libzmq"] =
        std::to_string(major) + "." + std::to_string(minor) + "." + std::to_string(patch);
#ifdef __linux__
    if (cfg.value("read_hardware", true)) {
        for (auto name : {"model", "serial-number"})
            try {
                auto data = readFile(fs::path("/proc/device-tree") / name);
                data.resize(data.find('\0') == string::npos ? data.size() : data.find('\0'));
                out[string(name) == "model" ? "pc2_model" : "pc2_serial"] = trim(data);
            } catch (...) {
            }
        std::error_code ec;
        for (auto &e : fs::directory_iterator("/sys/bus/usb/devices", ec)) {
            Json info = {{"sysfs", e.path().filename().string()}};
            for (auto k : {"idVendor", "idProduct", "product", "manufacturer", "serial", "bcdDevice"})
                try {
                    info[k] = trim(readFile(e.path() / k));
                } catch (...) {
                }
            if (info.contains("idVendor"))
                out["usb_devices"].push_back(info);
        }
    }
#endif
    return out;
}
void identities(Json &hardware, const Json &cfg) {
    for (const string side : {"left", "right"}) {
        auto file = fs::path(cfg.value("hand_identity_dir", "/run/g1-brainco")) / (side + ".ini");
        Json info = {{"source", file.string()}};
        try {
            bool hand = false;
            for (auto &raw : split(readFile(file), '\n')) {
                auto line = trim(raw);
                if (line.empty())
                    continue;
                if (line.front() == '[') {
                    hand = line == "[hand]";
                    continue;
                }
                auto i = line.find('=');
                if (hand && i != string::npos)
                    info[trim(line.substr(0, i))] = trim(line.substr(i + 1));
            }
            if (info.size() == 1)
                info["unavailable"] = "missing hand section";
        } catch (...) {
            info["unavailable"] = "identity unavailable";
        }
        auto &hands = hardware["hand_identity"];
        if (!hands.contains(side) || !info.contains("unavailable"))
            hands[side] = info;
    }
}

struct Output {
    int fd = -1;
    std::uint64_t offset = 0;
    ~Output() {
        if (fd >= 0)
            close(fd);
    }
    void put(const fs::path &path, const string &bytes) {
        if (fd < 0)
            fd = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd < 0)
            throw Error(503, "cannot create capture stream");
        for (size_t i = 0; i < bytes.size();) {
            auto n = write(fd, bytes.data() + i, bytes.size() - i);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                throw Error(503, "capture storage write failed");
            offset += n;
            i += n;
        }
    }
    void flush() {
        if (fd >= 0 && fsync(fd))
            throw Error(503, "capture sync failed");
    }
};
struct Sample {
    std::int64_t ns, wall;
    Frame frame;
};
class Stream {
    string name;
    fs::path dir;
    Json source, observed = Json::object(), issue;
    std::int64_t age, started = 0, last = 0, ended = 0;
    uint64_t samples = 0, dropped = 0, skipped = 0, gaps = 0;
    bool failed = false, closed = false;
    size_t capacity;
    std::mutex mu;
    std::condition_variable available;
    std::deque<Sample> queue;
    std::thread writer;
    void writeLoop() {
        Output index, blob;
        const auto path = dir / "index.jsonl";
        index.put(path, "");
        std::optional<uint64_t> seq;
        for (;;) {
            std::unique_lock lock(mu);
            available.wait(lock, [&] { return !queue.empty() || closed; });
            if (queue.empty())
                break;
            auto item = std::move(queue.front());
            queue.pop_front();
            lock.unlock();
            auto &[row, bytes] = item.frame;
            row["robot_monotonic_ns"] = item.ns;
            row["robot_unix_ns"] = item.wall;
            if (!bytes.empty()) {
                row["offset"] = blob.offset;
                row["length"] = bytes.size();
                blob.put(dir / "frames.bin", bytes);
            }
            index.put(path, row.dump() + "\n");
            lock.lock();
            if (item.ns - (last ? last : started) > age)
                ++gaps;
            ++samples;
            last = item.ns;
            if (name == "depth") {
                if (row.contains("seq") && row.at("seq").is_number_unsigned()) {
                    uint64_t n = row.at("seq");
                    if (seq && n != *seq + 1)
                        ++gaps;
                    seq = n;
                } else
                    seq.reset();
            }
            for (auto field : {"serial", "camera_calibration", "scale", "frame", "version", "mode_machine",
                               "frame_id", "fields"})
                if (row.contains(field))
                    observed[field] = row[field];
        }
        blob.flush();
        index.flush();
    }

  public:
    const bool enabled;
    Stream(string id, const fs::path &root, Json config, std::int64_t stale)
        : name(std::move(id)), dir(root / name), source(std::move(config)), age(stale),
          capacity(name == "body" || name == "left_hand" || name == "right_hand" ? 128 : 8),
          enabled(source.value("enabled", true)) {
        if (!enabled)
            return;
        fs::create_directory(dir);
        started = mono();
        writer = std::thread([this] {
            try {
                writeLoop();
            } catch (...) {
                fail("capture storage write failed", true);
            }
        });
    }
    ~Stream() { finish(mono()); }
    void fail(const string &message, bool fatal = false) {
        std::lock_guard lock(mu);
        issue = message;
        if (fatal)
            failed = true;
        else
            ++dropped;
    }
    void downsample() {
        std::lock_guard lock(mu);
        ++skipped;
    }
    void offer(std::int64_t ns, std::int64_t wall, Frame frame) {
        std::lock_guard lock(mu);
        if (failed || closed)
            return;
        if (queue.size() >= capacity) {
            ++dropped;
            return;
        }
        queue.push_back({ns, wall, std::move(frame)});
        available.notify_one();
    }
    void finish(std::int64_t end) {
        if (!writer.joinable())
            return;
        {
            std::lock_guard lock(mu);
            closed = true;
            ended = end;
        }
        available.notify_one();
        writer.join();
    }
    Json status() {
        std::lock_guard lock(mu);
        bool stale = started && (ended ? ended : mono()) - (last ? last : started) > age;
        Json err = issue;
        string state;
        if (!enabled)
            state = "disabled";
        else if (!samples && (failed || closed || stale)) {
            state = "unavailable";
            if (err.is_null())
                err = "no samples received";
        } else if (closed)
            state = (stale || failed || dropped || gaps) ? "partial" : "complete";
        else if (failed)
            state = "partial";
        else if (stale) {
            state = "stale";
            if (err.is_null())
                err = "no recent samples";
        } else
            state = samples ? "recording" : "waiting";
        return {{"state", state},         {"enabled", enabled},
                {"samples", samples},     {"dropped", dropped},
                {"downsampled", skipped}, {"gaps", gaps},
                {"error", err},           {"source", source},
                {"observed", observed},   {"last_monotonic_ns", last ? Json(last) : Json(nullptr)}};
    }
};
#if defined(G1_LEGACY_DDS_CLOUD) || defined(G1_LEGACY_ROS1)
Frame cloud(uint64_t w, uint64_t h, bool big, uint64_t step, uint64_t stride, bool dense, const string &frame,
            std::int64_t stamp, const Json &fields, const std::vector<uint8_t> &bytes) {
    if (!w || !h || !step || fields.empty() || stride < w * step || bytes.size() != h * stride ||
        bytes.size() > 64 * 1024 * 1024)
        throw Error(400, "invalid PointCloud2 geometry");
    return {Json{{"width", w},
                 {"height", h},
                 {"is_bigendian", big},
                 {"point_step", step},
                 {"row_step", stride},
                 {"is_dense", dense},
                 {"fields", fields},
                 {"frame_id", frame},
                 {"source_stamp_ns", stamp},
                 {"encoding", "PointCloud2.data"}},
            string(bytes.begin(), bytes.end())};
}
#endif

#ifdef G1_WITH_DDS
using Body = unitree_hg::msg::dds_::LowState_;
using Hands = unitree_go::msg::dds_::MotorStates_;
template <class Motor> Json motor(const Motor &m) {
    return {{"q", m.q()},       {"dq", m.dq()},
            {"ddq", m.ddq()},   {"tau_est", m.tau_est()},
            {"mode", m.mode()}, {"temperature", m.temperature()}};
}
Frame decode(const Body &msg) {
    auto &imu = msg.imu_state();
    Json row = {{"tick", msg.tick()},
                {"version", msg.version()},
                {"mode_machine", msg.mode_machine()},
                {"mode_pr", msg.mode_pr()},
                {"imu",
                 {{"quaternion", imu.quaternion()},
                  {"gyroscope", imu.gyroscope()},
                  {"accelerometer", imu.accelerometer()},
                  {"rpy", imu.rpy()},
                  {"temperature", imu.temperature()}}}};
    for (auto &m : msg.motor_state()) {
        auto data = motor(m);
        data["vol"] = m.vol();
        data["motorstate"] = m.motorstate();
        row["motors"].push_back(data);
    }
    return {row, {}};
}
Frame decode(const Hands &msg) {
    if (msg.states().size() < 6)
        throw Error(400, "incomplete hand state");
    Json row;
    for (auto &m : msg.states()) {
        auto data = motor(m);
        data["lost"] = m.lost();
        row["motors"].push_back(data);
    }
    return {row, {}};
}
#ifdef G1_LEGACY_DDS_CLOUD
using Cloud = sensor_msgs::msg::dds_::PointCloud2_;
Frame decode(const Cloud &msg) {
    auto &stamp = msg.header().stamp();
    Json fields = Json::array();
    for (auto &f : msg.fields())
        fields.push_back(
            {{"name", f.name()}, {"offset", f.offset()}, {"datatype", f.datatype()}, {"count", f.count()}});
    return cloud(msg.width(), msg.height(), msg.is_bigendian(), msg.point_step(), msg.row_step(),
                 msg.is_dense(), msg.header().frame_id(), stamp.sec() * 1000000000LL + stamp.nanosec(),
                 fields, msg.data());
}
#endif
template <class T>
void recordDDS(Stream &stream, const Json &src, const Json &cfg, std::atomic<bool> &halt, bool body = false) {
    dds::domain::DomainParticipant domain(cfg.value("dds_domain", 0));
    dds::sub::Subscriber sub(domain);
    auto qos = sub.default_datareader_qos();
    qos << dds::core::policy::History::KeepLast(body ? 128 : 8);
    dds::topic::Topic<T> topic(domain, src.at("topic").get<string>());
    dds::sub::DataReader<T> reader(sub, topic, qos);
    auto hz = body ? cfg.value("body_max_hz", 50.0) : 0;
    auto period = hz > 0 ? static_cast<int64_t>(std::min(1e15, 1e9 / hz)) : 0;
    int64_t previous = 0;
    while (!halt) {
        for (const auto &sample : reader.take()) {
            if (!sample.info().valid())
                continue;
            auto now = mono(), wall = unixTime();
            if (period && now - previous < period) {
                stream.downsample();
                continue;
            }
            previous = now;
            try {
                stream.offer(now, wall, decode(sample.data()));
            } catch (...) {
                stream.fail("invalid DDS sample");
            }
        }
        std::this_thread::sleep_for(1ms);
    }
}
#endif
#ifdef G1_LEGACY_ROS1
void recordRos(Stream &stream, const Json &src, std::atomic<bool> &halt) {
    if (!ros::isInitialized())
        ros::init(ros::M_string{}, "g1_legacy_capture",
                  ros::init_options::NoSigintHandler | ros::init_options::AnonymousName);
    if (!ros::isStarted())
        ros::start();
    ros::NodeHandle node;
    auto listener = node.subscribe<sensor_msgs::PointCloud2>(
        src.at("topic").get<string>(), 8, [&](const sensor_msgs::PointCloud2::ConstPtr &msg) {
            try {
                auto now = mono(), wall = unixTime();
                auto fields = Json::array();
                for (auto &f : msg->fields)
                    fields.push_back({{"name", f.name},
                                      {"offset", f.offset},
                                      {"datatype", f.datatype},
                                      {"count", f.count}});
                stream.offer(now, wall,
                             cloud(msg->width, msg->height, msg->is_bigendian, msg->point_step, msg->row_step,
                                   msg->is_dense, msg->header.frame_id, msg->header.stamp.toNSec(), fields,
                                   msg->data));
            } catch (...) {
                stream.fail("invalid ROS1 PointCloud2");
            }
        });
    while (!halt && ros::ok()) {
        ros::spinOnce();
        std::this_thread::sleep_for(10ms);
    }
}
#endif

class Recorder final : public Sensors {
    Json cfg, hardware;
    std::map<string, std::unique_ptr<Stream>> streams;
    std::vector<std::thread> workers;
    std::atomic<bool> halt{false};
    void producer(Stream &stream, const string &name, const Json &src) {
        if (name == "rgb" || name == "depth") {
            ZSocket sub(ZMQ_SUB, src.at("endpoint").get<string>());
            while (!halt) {
                auto packet = sub.receive();
                if (!packet)
                    continue;
                auto ns = mono(), wall = unixTime();
                try {
                    stream.offer(ns, wall, cameraFrame(name, *packet));
                } catch (...) {
                    stream.fail("malformed camera packet");
                }
            }
            return;
        }
        if (name == "lidar" && src.at("transport") == "ros1") {
#ifdef G1_LEGACY_ROS1
            recordRos(stream, src, halt);
#else
            stream.fail("ROS1 support was not built", true);
#endif
            return;
        }
#ifdef G1_WITH_DDS
        if (name == "body")
            recordDDS<Body>(stream, src, cfg, halt, true);
        else if (name == "lidar") {
#ifdef G1_LEGACY_DDS_CLOUD
            recordDDS<Cloud>(stream, src, cfg, halt);
#else
            stream.fail("DDS PointCloud2 IDL unavailable", true);
#endif
        } else
            recordDDS<Hands>(stream, src, cfg, halt);
#else
        stream.fail("DDS support was not built", true);
#endif
    }
    void closeStreams() {
        auto end = mono();
        halt = true;
        for (auto &t : workers)
            if (t.joinable())
                t.join();
        for (auto &entry : streams)
            entry.second->finish(end);
    }

  public:
    Recorder(const fs::path &dir, const Json &config) : cfg(config), hardware(inventory(config)) {
        auto stale = cfg.value("stale_seconds", 3.0), hz = cfg.value("body_max_hz", 50.0);
        if (!(stale > 0 && stale < 1e9) || hz < 0)
            throw Error(400, "invalid sensor timing");
        identities(hardware, cfg);
        Json defaults = {{"body", {{"topic", "rt/lowstate"}}},
                         {"left_hand", {{"topic", "rt/brainco/left/state"}}},
                         {"right_hand", {{"topic", "rt/brainco/right/state"}}},
                         {"rgb", {{"endpoint", "tcp://127.0.0.1:55555"}}},
                         {"depth", {{"endpoint", "tcp://127.0.0.1:55556"}}},
                         {"lidar", {{"transport", "dds"}, {"topic", "rt/utlidar/cloud_livox_mid360"}}}};
#ifdef G1_WITH_DDS
        auto nic = cfg.value("dds_interface", "br0");
        if (!std::regex_match(nic, std::regex("[[:alnum:]_.-]{1,15}")))
            throw Error(400, "invalid DDS interface");
        string xml = "<CycloneDDS><Domain><General><NetworkInterfaceAddress>" + nic +
                     "</NetworkInterfaceAddress></General></Domain></CycloneDDS>";
        if (setenv("CYCLONEDDS_URI", xml.c_str(), 1))
            throw Error(503, "DDS configuration unavailable");
#endif
        try {
            for (auto &[name, source] : defaults.items()) {
                source.update(cfg.value(name, Json::object()));
                if (name == "lidar" && source.at("transport") != "ros1" && source.at("transport") != "dds")
                    throw Error(400, "lidar transport must be dds or ros1");
                auto &item = streams[name];
                item = std::make_unique<Stream>(name, dir, source, static_cast<int64_t>(stale * 1e9));
                if (!item->enabled)
                    continue;
                workers.emplace_back([this, id = string(name), src = source, stream = item.get()] {
                    try {
                        producer(*stream, id, src);
                    } catch (...) {
                        stream->fail("sensor transport unavailable", true);
                    }
                });
            }
        } catch (...) {
            closeStreams();
            throw;
        }
    }
    ~Recorder() override { closeStreams(); }
    Json status() override {
        Json result = {{"hardware", hardware}};
        for (auto &entry : streams)
            result["streams"][entry.first] = entry.second->status();
        return result;
    }
    Json stop() override {
        closeStreams();
        identities(hardware, cfg);
        return status();
    }
};
} // namespace
std::unique_ptr<Sensors> sensors(const fs::path &dir, const Json &cfg) {
    return std::make_unique<Recorder>(dir, cfg);
}
} // namespace g1::legacy
