#include "g1/episode.hpp"
#include "g1/jpeg_size.hpp"
#include "g1/net.hpp"
#include <array>
#include <chrono>
#include <cmath>
#include <ctime>
#include <map>
#include <random>
#include <set>
#include <algorithm>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <thread>

namespace g1 {
namespace {
namespace fs = std::filesystem;
using J = nlohmann::json;
std::string number(std::uint64_t value, int width) {
    std::ostringstream s;
    s << std::setw(width) << std::setfill('0') << value;
    return s.str();
}
void header(std::ostream &out, const std::string &task, int fps, std::pair<int, int> dims) {
    const auto now = std::time(nullptr);
    std::tm local{};
    localtime_r(&now, &local);
    std::ostringstream date;
    date << std::put_time(&local, "%Y-%m-%d");
    J camera{{"width", dims.first}, {"height", dims.second}, {"fps", fps}};
    J groups = J::object();
    for (auto part : {"left_arm", "left_ee", "right_arm", "right_ee", "body"})
        groups[part] = J::array();
    J info{{"version", "1.0.0"},
           {"date", date.str()},
           {"author", "G1ServerCpp"},
           {"image", camera},
           {"depth", camera},
           {"joint_names", groups},
           {"audio", {{"sample_rate", 16000}, {"channels", 1}, {"format", "PCM"}, {"bits", 16}}},
           {"tactile_names", {{"left_ee", J::array()}, {"right_ee", J::array()}}},
           {"sim_state", ""}};
    J text{{"goal", task}, {"desc", ""}, {"steps", ""}};
    out << R"({"info":)" << info.dump() << R"(,"text":)" << text.dump() << R"(,"data":[)" << '\n';
}
fs::path make_episode(const fs::path &root) {
    fs::create_directories(root);
    std::uint64_t next = 0;
    for (const auto &entry : fs::directory_iterator(root)) {
        const auto name = entry.path().filename().string();
        if (name.compare(0, 8, "episode_") == 0 && name.size() > 8 && name.size() <= 20 &&
            name.find_first_not_of("0123456789", 8) == std::string::npos)
            next = std::max<std::uint64_t>(next, std::stoull(name.substr(8)) + 1);
    }
    for (;;) {
        auto dir = root / ("episode_" + number(next++, 4));
        if (!fs::create_directory(dir))
            continue;
        fs::permissions(dir, fs::perms::owner_all, fs::perm_options::replace);
        for (auto child : {"colors", "depths", "audios"})
            fs::create_directory(dir / child);
        return dir;
    }
}

constexpr double window_seconds = 30;
constexpr std::size_t MiB = 1024 * 1024;
constexpr std::size_t ring_budget = 1536 * MiB;
constexpr std::size_t queue_budget = 96 * MiB;
constexpr std::size_t max_entries = 16384;
constexpr std::array<const char *, 4> channels{"front", "left", "right", "sensors"};
constexpr int sensors = 3;

double wall_now() {
    using namespace std::chrono;
    return duration<double>(system_clock::now().time_since_epoch()).count();
}

std::string uuid() {
    std::random_device rd;
    std::uniform_int_distribution<unsigned> digit(0, 15);
    std::string result;
    for (int i = 0; i < 32; ++i) {
        if (i == 8 || i == 12 || i == 16 || i == 20)
            result += '-';
        unsigned v = digit(rd);
        if (i == 12)
            v = 4;
        if (i == 16)
            v = (v & 3) | 8;
        result += "0123456789abcdef"[v];
    }
    return result;
}

struct Entry {
    double stamp;
    int channel;
    std::shared_ptr<const Bytes> jpeg; // shared by ring and all recording writers
    J item;

    std::size_t cost() const {
        return jpeg ? jpeg->size() + 128 : 32768; // conservative charge for the fixed sensor schema
    }
};
using Row = std::shared_ptr<const Entry>;
using Counts = std::array<std::uint64_t, 3>;
J counts(const Counts &value) {
    return {{"front", value[0]}, {"left", value[1]}, {"right", value[2]}};
}

struct Progress {
    std::uint64_t frames = 0, samples = 0;
    Counts cameras{};
};

std::ofstream stream(const fs::path &path) {
    std::ofstream f;
    f.exceptions(std::ios::badbit | std::ios::failbit);
    f.open(path, std::ios::binary | std::ios::trunc);
    return f;
}

bool valid_frame(const J &item) {
    return item.is_object() && item.contains("states") && item.contains("actions") &&
           item.at("states").is_object() && item.at("actions").is_object();
}

enum class Kind { manual, emergency, live };

// Each output owns its indices and JPEG files. A legacy data.json row may refer
// to an earlier exposure; the independent images.jsonl never synthesizes frames.
struct OutputFiles {
    const std::string id = uuid();
    fs::path dir;
    const std::string source, task;
    const int fps;
    const Kind kind;
    double created, first = INFINITY, last = -INFINITY;
    std::ofstream data, samples, images;
    Progress progress;
    std::set<std::string> missing, reference_only;
    std::array<std::string, 3> paths;
    std::array<double, 4> stamps{{-INFINITY, -INFINITY, -INFINITY, -INFINITY}};
    std::pair<int, int> dims{};

    OutputFiles(const fs::path &base, int rate, std::string src, std::string name, double time, Kind type)
        : source(std::move(src)), task(std::move(name)), fps(rate), kind(type), created(time) {
        if (kind != Kind::manual) {
            fs::create_directories(base);
            dir = base / ((kind == Kind::live ? "live_" : "emergency_") + id);
            if (!fs::create_directory(dir))
                throw std::runtime_error("duplicate_episode");
            fs::permissions(dir, fs::perms::owner_all, fs::perm_options::replace);
            fs::create_directory(dir / "colors");
        } else {
            dir = make_episode(base);
            data = stream(dir / "data.json.partial");
        }
        samples = stream(dir / "sensors.jsonl");
        images = stream(dir / "images.jsonl");
    }
    void check_feedback(const J &s) {
        auto all = [&](const char *name, size_t n, bool raw = false) {
            auto it = s.find(name);
            if (it == s.end() || !it->is_array() || it->size() != n)
                return false;
            for (const auto &v : *it) {
                if (raw) {
                    if (!v.is_array() || (v.size() != 9 && v.size() != 12) ||
                        !std::all_of(v.begin(), v.end(), [](const J &w) { return w.is_number(); }))
                        return false;
                } else if (!v.is_number())
                    return false;
            }
            return true;
        };
        if (!all("joints", 29))
            missing.insert("joints");
        for (auto hand : {"handLeft", "handRight"})
            if (!all(hand, 6))
                missing.insert(hand);
        for (const std::string side : {"Left", "Right"}) {
            const auto name = "touch" + side;
            if (all(name.c_str(), 5) || all(("touchRaw" + side).c_str(), 5, true))
                continue;
            // A sustained trigger invalidates the force, but the original
            // packet is still present. Preserve the distinction in the manifest.
            auto packet = s.find("touchPacket" + side);
            if (packet == s.end() || !packet->is_object() || !packet->contains("fingers") ||
                !packet->at("fingers").is_array() || packet->at("fingers").size() != 5) {
                missing.insert(name);
                continue;
            }
            size_t index = 0;
            for (const auto &finger : packet->at("fingers")) {
                if (!finger.is_object() || !finger.contains("status") || !finger.at("status").is_number_integer() ||
                    !finger.contains("values") || !finger.at("values").is_array() ||
                    (finger.at("values").size() != 9 && finger.at("values").size() != 12) ||
                    !std::all_of(finger.at("values").begin(), finger.at("values").end(),
                                 [](const J &v) { return v.is_number(); })) {
                    missing.insert(name);
                } else if (!s.contains(name) || !s.at(name).is_array() || index >= s.at(name).size() ||
                           !s.at(name)[index].is_number()) {
                    reference_only.insert(name + std::to_string(index));
                }
                ++index;
            }
        }
    }

    void write(const Entry &e) {
        if (!std::isfinite(first))
            first = e.stamp;
        double t = e.stamp - first;
        if (t < 0 || e.stamp < stamps[e.channel])
            throw std::runtime_error("non_monotonic_episode");
        last = std::max(last, e.stamp);
        auto &previous = stamps[e.channel];
        if (e.stamp - std::max(previous, first) > .15)
            missing.insert(channels[e.channel]);
        previous = e.stamp;
        if (e.channel != sensors) {
            const auto &bytes = *e.jpeg;
            const auto *p = reinterpret_cast<const char *>(bytes.data());
            auto size = jpeg_size(std::string_view(p, bytes.size()));
            if (e.channel == 0) {
                if (dims.first && size != dims)
                    throw std::runtime_error("image_size_changed");
                dims = size;
            }
            auto &n = progress.cameras[e.channel];
            auto &path = paths[e.channel];
            path = "colors/" + number(n, 6) + "_color_" + std::to_string(e.channel) + ".jpg";
            auto f = stream(dir / path);
            f.write(p, static_cast<std::streamsize>(bytes.size()));
            f.close();
            images << J{{"t", t}, {"camera", channels[e.channel]}, {"path", path}}.dump() << '\n';
            ++n;
            return;
        }

        auto item = e.item;
        item["t"] = t;
        if (item.contains("telemetry") && item["telemetry"].is_object()) {
            item["telemetry"]["t"] = t;
            check_feedback(item.at("telemetry"));
        } else
            missing.insert("telemetry");
        samples << item.dump() << '\n';
        ++progress.samples;
        if (kind != Kind::manual || !valid_frame(item) || e.stamp - stamps[0] > .15)
            return;
        if (!progress.frames)
            header(data, task, fps, dims);
        item["idx"] = progress.frames;
        item["colors"] = J::object();
        for (size_t k = 0; k < paths.size(); ++k)
            if (e.stamp - stamps[k] <= .15)
                item["colors"]["color_" + std::to_string(k)] = paths[k];
        if (!item.contains("depths"))
            item["depths"] = J::object();
        for (auto field : {"audios", "tactiles", "sim_state"})
            if (!item.contains(field))
                item[field] = nullptr;
        if (progress.frames)
            data << ",\n";
        data << item.dump();
        ++progress.frames;
    }

    std::string finish(std::uint64_t dropped, bool interrupted = false) {
        samples.close();
        images.close();
        if (kind == Kind::manual) {
            if (progress.frames)
                data << "\n]}\n";
            data.close();
        }
        if (!std::isfinite(first))
            return "episode_empty";
        for (size_t k = 0; k < stamps.size(); ++k)
            if (last - stamps[k] > .15)
                missing.insert(channels[k]);
        if (interrupted)
            missing.insert("interrupted");
        const char *label = kind == Kind::manual ? "manual" : kind == Kind::live ? "live" : "emergency";
        J ready{{"id", id}, {"source", source}, {"kind", label},
                {"created", created}, {"duration", last - first}, {"frames", counts(progress.cameras)},
                {"samples", progress.samples}, {"dropped", dropped}, {"missing", missing},
                {"referenceOnly", reference_only}, {"complete", missing.empty() && !dropped}, {"aligned", progress.frames},
                {"interrupted", interrupted}};
        auto marker = stream(dir / "ready.json.partial");
        marker << ready.dump() << '\n';
        marker.close();
        if (progress.frames)
            fs::rename(dir / "data.json.partial", dir / "data.json");
        fs::rename(dir / "ready.json.partial", dir / "ready.json");
        return kind != Kind::manual || progress.frames ? "" : "episode_no_front";
    }
};
} // namespace

struct EpisodeWriter::Impl {
    using Rows = std::map<std::pair<double, int>, Row>;
    struct Request {
        Row row;
        double stamp = 0, wall = 0;
        std::string source, task;
        // Manual queue: null row with a source starts the file, null without
        // a source closes it. Rolling queue: null freezes a clip at stamp.
        bool live = false;
    };
    struct Clip {
        std::string source;
        double created;
        std::uint64_t dropped;
        std::vector<Row> rows;
    };
    const fs::path root;
    const int fps;
    std::mutex mutex;
    std::condition_variable incoming, available, frozen;
    std::deque<Request> rolling, manual;
    std::deque<Clip> clips, live_clips;
    std::size_t queued_bytes = 0, rolling_bytes = 0;
    unsigned emergency_pending = 0;
    bool live_pending = false;
    bool recording = false, flushing = false, closing = false, sealed = false;
    Progress progress, buffered;
    std::uint64_t dropped = 0, buffer_dropped = 0, legacy_index = 0;
    std::array<double, 4> latest{{-INFINITY, -INFINITY, -INFINITY, -INFINITY}};
    double buffer_seconds = 0, last_loss = -INFINITY, newest_queued = -INFINITY;
    std::string error, emergency_error, last_id, last_emergency_id;
    std::string live_error, last_live_id;
    std::thread spool, writer, saver, live_saver;

    Impl(std::string path, int frequency) : root(std::move(path)), fps(frequency) {
        if (root.empty() || fps <= 0 || fps > 1000)
            throw std::invalid_argument("bad_episode_config");
        try {
            spool = std::thread(&Impl::collect, this);
            writer = std::thread(&Impl::record, this);
            saver = std::thread(&Impl::save, this, Kind::emergency);
            live_saver = std::thread(&Impl::save, this, Kind::live);
        } catch (...) {
            shutdown();
            throw;
        }
    }
    ~Impl() { shutdown(); }
    void shutdown() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            closing = true;
            if (recording)
                close_locked();
        }
        incoming.notify_one();
        available.notify_one();
        if (spool.joinable())
            spool.join();
        if (writer.joinable())
            writer.join();
        if (saver.joinable())
            saver.join();
        if (live_saver.joinable())
            live_saver.join();
    }
    void close_locked() {
        manual.emplace_back();
        recording = false;
        flushing = true;
        available.notify_one();
    }

    void lost(double stamp) {
        ++buffer_dropped;
        last_loss = std::max(last_loss, stamp);
    }
    void push(Row row) {
        std::lock_guard<std::mutex> lock(mutex);
        if (closing || row->stamp <= latest[row->channel])
            return;
        latest[row->channel] = row->stamp;
        if (rolling_bytes + row->cost() <= queue_budget && rolling.size() < max_entries) {
            rolling_bytes += row->cost();
            rolling.push_back({row, 0, 0, {}, {}});
            newest_queued = std::max(newest_queued, row->stamp);
            incoming.notify_one();
        } else
            lost(row->stamp);
        if (!recording)
            return;
        if (queued_bytes + row->cost() > queue_budget || manual.size() >= max_entries) {
            ++dropped;
            return;
        }
        queued_bytes += row->cost();
        manual.push_back({std::move(row), 0, 0, {}, {}});
        available.notify_one();
    }

    // Keep the history on its own thread. The producer/stop mutex protects
    // inbox operations only; copying a frozen clip never delays motion or stop.
    void collect() {
        Rows ring;
        Progress buffered_now;
        std::size_t bytes = 0;
        double newest = -INFINITY;
        auto seen = std::chrono::steady_clock::now();
        for (;;) {
            Request r;
            bool timeout = false;
            {
                std::unique_lock<std::mutex> lock(mutex);
                timeout = !incoming.wait_for(lock, std::chrono::seconds(1),
                                             [this] { return closing || !rolling.empty(); });
                if (!timeout) {
                    if (rolling.empty())
                        break;
                    r = std::move(rolling.front());
                    rolling.pop_front();
                    if (r.row)
                        rolling_bytes -= r.row->cost();
                }
            }
            auto now = std::chrono::steady_clock::now();
            const bool freeze = !timeout && !r.row;
            if (r.row) {
                const auto &e = *r.row;
                newest = std::max(newest, e.stamp);
                seen = now;
                bytes += e.cost();
                if (e.channel == sensors)
                    ++buffered_now.samples;
                else
                    ++buffered_now.cameras[e.channel];
                ring.emplace(std::make_pair(e.stamp, e.channel), std::move(r.row));
            }
            const double end = freeze ? r.stamp : newest + std::chrono::duration<double>(now - seen).count();
            const double begin = end - window_seconds;
            std::uint64_t overflow = 0;
            double lost_at = -INFINITY;
            while (!ring.empty() &&
                   (ring.begin()->first.first < begin || bytes > ring_budget || ring.size() > max_entries)) {
                if (ring.begin()->first.first >= begin) {
                    ++overflow;
                    lost_at = ring.begin()->first.first;
                }
                const auto channel = ring.begin()->second->channel;
                if (channel == sensors)
                    --buffered_now.samples;
                else
                    --buffered_now.cameras[channel];
                bytes -= ring.begin()->second->cost();
                ring.erase(ring.begin());
            }
            Clip clip{std::move(r.source), r.wall, 0, {}};
            if (freeze) {
                clip.rows.reserve(ring.size());
                for (const auto &item : ring) {
                    if (item.first.first > end)
                        break;
                    clip.rows.push_back(item.second);
                }
                if (!clip.rows.empty())
                    clip.created -= end - clip.rows.front()->stamp;
            }
            std::lock_guard<std::mutex> lock(mutex);
            buffered = buffered_now;
            buffer_seconds = ring.empty() ? 0. : ring.rbegin()->first.first - ring.begin()->first.first;
            buffer_dropped += overflow;
            last_loss = std::max(lost_at, last_loss);
            if (freeze) {
                if (last_loss >= begin && last_loss <= end)
                    clip.dropped = buffer_dropped;
                (r.live ? live_clips : clips).push_back(std::move(clip));
                frozen.notify_all();
            }
        }
        std::lock_guard<std::mutex> lock(mutex);
        sealed = true;
        frozen.notify_all();
    }

    // A slow manual snapshot must never occupy either emergency slot, or
    // make the emergency writer wait for thousands of JPEG writes to finish.
    void save(Kind kind) {
        auto &queue = kind == Kind::live ? live_clips : clips;
        for (;;) {
            Clip clip;
            {
                std::unique_lock<std::mutex> lock(mutex);
                frozen.wait(lock, [&] { return sealed || !queue.empty(); });
                if (queue.empty())
                    return;
                clip = std::move(queue.front());
                queue.pop_front();
            }
            std::string failure, id;
            try {
                if (clip.rows.empty())
                    failure = "episode_empty";
                else {
                    OutputFiles out(root, fps, clip.source, {}, clip.created, kind);
                    for (const auto &row : clip.rows)
                        out.write(*row);
                    failure = out.finish(clip.dropped);
                    id = out.id;
                }
            } catch (...) {
                failure = "episode_write_failed";
            }
            std::lock_guard<std::mutex> lock(mutex);
            if (kind == Kind::live) {
                live_error = failure;
                if (failure.empty())
                    last_live_id = id;
                live_pending = false;
                continue;
            }
            if (!failure.empty())
                emergency_error = failure;
            if (!id.empty())
                last_emergency_id = id;
            --emergency_pending;
        }
    }

    void record() {
        std::unique_ptr<OutputFiles> out;
        Rows pending;
        std::size_t pending_bytes = 0;
        for (;;) {
            Request r;
            bool interrupted;
            std::uint64_t skipped;
            {
                std::unique_lock<std::mutex> lock(mutex);
                available.wait(lock, [this] { return closing || !manual.empty(); });
                if (manual.empty())
                    return;
                r = std::move(manual.front());
                manual.pop_front();
                if (r.row)
                    queued_bytes -= r.row->cost();
                skipped = dropped;
                interrupted = closing;
            }
            try {
                if (!r.source.empty()) {
                    out = std::make_unique<OutputFiles>(root, fps, r.source, r.task, r.wall, Kind::manual);
                    continue;
                }
                if (r.row) {
                    pending_bytes += r.row->cost();
                    pending.emplace(std::make_pair(r.row->stamp, r.row->channel), r.row);
                }
                // Sort independently arriving streams by acquisition time.
                // Tied camera stamps precede the corresponding sensor record.
                while (!pending.empty() &&
                       (!r.row || pending_bytes > queue_budget ||
                        pending.rbegin()->first.first - pending.begin()->first.first > .15)) {
                    auto row = std::move(pending.begin()->second);
                    pending.erase(pending.begin());
                    pending_bytes -= row->cost();
                    if (std::isfinite(out->first) && row->stamp < out->first) {
                        std::lock_guard<std::mutex> lock(mutex);
                        ++dropped;
                        ++skipped;
                        continue;
                    }
                    out->write(*row);
                }
                if (r.row) {
                    std::lock_guard<std::mutex> lock(mutex);
                    progress = out->progress;
                    continue;
                }
                auto failure = out->finish(skipped, interrupted);
                {
                    std::lock_guard<std::mutex> lock(mutex);
                    progress = out->progress;
                    error = failure;
                    if (failure != "episode_empty")
                        last_id = out->id;
                    flushing = false;
                }
                out.reset();
            } catch (...) {
                // Do not disturb rolling capture or an already frozen stop clip.
                std::deque<Request> abandoned;
                {
                    std::lock_guard<std::mutex> lock(mutex);
                    abandoned.swap(manual);
                    dropped += pending.size() + abandoned.size() + bool(r.row);
                    recording = flushing = false;
                    queued_bytes = 0;
                    error = "episode_write_failed";
                }
                out.reset();
                pending.clear();
                pending_bytes = 0;
            }
        }
    }
};

EpisodeWriter::EpisodeWriter(std::string root, int fps)
    : impl_(std::make_unique<Impl>(std::move(root), fps)) {}
EpisodeWriter::~EpisodeWriter() = default;

bool EpisodeWriter::start(std::string task, std::string source) {
    auto &s = *impl_;
    std::lock_guard<std::mutex> lock(s.mutex);
    if (s.closing || s.recording || s.flushing || task.size() > 4096 || source.empty() || source.size() > 64)
        return false;
    s.manual.push_back({nullptr, 0., wall_now(), std::move(source), std::move(task)});
    s.error.clear();
    s.progress = {};
    s.dropped = s.legacy_index = 0;
    s.recording = true;
    s.available.notify_one();
    return true;
}

bool EpisodeWriter::append(J item, std::string jpeg) {
    auto &s = *impl_;
    std::lock_guard<std::mutex> lock(s.mutex);
    if (!s.recording)
        return false;
    if (!valid_frame(item) || jpeg.size() < 4 || jpeg.compare(0, 2, "\xff\xd8", 2) != 0 ||
        jpeg.size() > 6 * MiB || s.manual.size() >= 128 || s.queued_bytes + jpeg.size() > 32 * MiB) {
        ++s.dropped;
        return false;
    }
    const auto t = double(s.legacy_index++) / s.fps;
    auto bytes = std::make_shared<Bytes>(jpeg.begin(), jpeg.end());
    auto image = std::make_shared<Entry>(Entry{t, 0, std::move(bytes), {}});
    auto sensor = std::make_shared<Entry>(Entry{t, sensors, {}, std::move(item)});
    s.queued_bytes += image->cost() + sensor->cost();
    s.manual.push_back({std::move(image), 0, 0, {}, {}});
    s.manual.push_back({std::move(sensor), 0, 0, {}, {}});
    s.available.notify_one();
    return true;
}

void EpisodeWriter::capture(J item, double stamp) {
    if (std::isfinite(stamp) && stamp >= 0 && item.is_object())
        impl_->push(std::make_shared<Entry>(Entry{stamp, sensors, {}, std::move(item)}));
}
void EpisodeWriter::image(const std::string &name, const Image &image) {
    auto index = std::find(channels.begin(), channels.begin() + sensors, name);
    if (index == channels.begin() + sensors || !std::isfinite(image.stamp) || image.stamp < 0 || !image.jpeg)
        return;
    const auto &bytes = *image.jpeg;
    try {
        if (bytes.size() > 6 * MiB)
            throw std::invalid_argument("oversize");
        jpeg_size(std::string_view(reinterpret_cast<const char *>(bytes.data()), bytes.size()));
    } catch (const std::invalid_argument &) {
        auto &s = *impl_;
        std::lock_guard<std::mutex> lock(s.mutex);
        s.lost(image.stamp);
        if (s.recording)
            ++s.dropped;
        return;
    }
    impl_->push(std::make_shared<Entry>(
        Entry{image.stamp, static_cast<int>(index - channels.begin()), image.jpeg, {}}));
}

void EpisodeWriter::emergency(double stamp, const std::string &source) {
    auto &s = *impl_;
    std::lock_guard<std::mutex> lock(s.mutex);
    if (!std::isfinite(stamp) || stamp < 0 || source.empty() || source.size() > 64 || s.closing) {
        s.emergency_error = "invalid_trigger";
        return;
    }
    if (s.emergency_pending >= 2) {
        s.emergency_error = "emergency_queue_full";
        return;
    }
    if (s.emergency_pending++ == 0)
        s.emergency_error.clear();
    s.rolling.push_back({nullptr, stamp, wall_now(), source, {}});
    s.incoming.notify_one();
}

bool EpisodeWriter::save_live(double stamp) {
    auto &s = *impl_;
    std::lock_guard<std::mutex> lock(s.mutex);
    if (s.closing || s.live_pending || s.emergency_pending)
        return false;
    if (!std::isfinite(stamp) || stamp < 0 || s.newest_queued < stamp - window_seconds) {
        s.live_error = "episode_empty";
        return false;
    }
    s.rolling.push_back({nullptr, stamp, wall_now(), "mac_live", {}, true});
    s.live_pending = true;
    s.live_error.clear();
    s.incoming.notify_one();
    return true;
}

bool EpisodeWriter::stop() {
    auto &s = *impl_;
    std::lock_guard<std::mutex> lock(s.mutex);
    if (!s.recording)
        return false;
    s.close_locked();
    return true;
}
J EpisodeWriter::status() const {
    auto &s = *impl_;
    std::lock_guard<std::mutex> lock(s.mutex);
    return {{"recording", s.recording},
            {"flushing", s.flushing},
            {"frames", s.progress.frames},
            {"samples", s.progress.samples},
            {"camera_frames", counts(s.progress.cameras)},
            {"dropped", s.dropped},
            {"error", s.error},
            {"last_id", s.last_id},
            {"emergency_flushing", s.emergency_pending != 0},
            {"emergency_error", s.emergency_error},
            {"last_emergency_id", s.last_emergency_id},
            {"live_flushing", s.live_pending},
            {"live_error", s.live_error},
            {"last_live_id", s.last_live_id},
            {"buffer_samples", s.buffered.samples},
            {"buffer_camera_frames", counts(s.buffered.cameras)},
            {"buffer_seconds", s.buffer_seconds},
            {"buffer_dropped", s.buffer_dropped}};
}
} // namespace g1
