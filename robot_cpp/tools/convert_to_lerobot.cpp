// Offline LeRobot v2.1 exporter. This program is separate from the control process.
#include "g1/jpeg_size.hpp"
#include <nlohmann/json.hpp>
#include <arrow/api.h>
#include <arrow/io/api.h>
#include <parquet/arrow/writer.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <fcntl.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;

namespace {
namespace fs = std::filesystem;
using J = nlohmann::json;
using Vec = std::array<float, 41>;
using Size = std::pair<int, int>;
using std::string;
constexpr char video_key[] = "observation.images.ego_view";
constexpr int chunk_size = 1000;

struct Options {
    fs::path raw, out;
    string task = "pick up the object on the table and place it into the basket";
    string robot = "unitree_g1_brainco_revo2", ffmpeg = "ffmpeg";
    int fps = 30;
    bool dry = false, force = false, legacy_fill = false;
};
void require(bool ok, const string &description) {
    if (!ok)
        throw std::runtime_error(description);
}
Options parse(int argc, char **argv) {
    Options o;
    for (int i = 1; i < argc; ++i) {
        string key(argv[i]);
        if (key == "--dry-run")
            o.dry = true;
        else if (key == "--force")
            o.force = true;
        else if (key == "--legacy-zero-fill")
            o.legacy_fill = true;
        else {
            require(++i < argc, "Missing option value");
            string value(argv[i]);
            if (key == "--raw")
                o.raw = value;
            else if (key == "--out")
                o.out = value;
            else if (key == "--robot-type")
                o.robot = value;
            else if (key == "--task")
                o.task = value;
            else if (key == "--ffmpeg")
                o.ffmpeg = value;
            else if (key == "--fps") {
                require(!value.empty() && value.find_first_not_of("0123456789") == string::npos,
                        "Invalid fps");
                o.fps = std::stoi(value);
            } else
                throw std::runtime_error("Unknown option " + key);
        }
    }
    require(!o.raw.empty() && fs::is_directory(o.raw) && !o.out.empty() && o.fps > 0 && o.fps <= 1000,
            "Usage: g1_lerobot --raw DIR --out DIR [--task TEXT] [--robot-type NAME] [--fps N] "
            "[--dry-run] [--force] [--legacy-zero-fill] [--ffmpeg PATH]");
    return o;
}
string pad(std::int64_t value, int width) {
    std::ostringstream s;
    s << std::setw(width) << std::setfill('0') << value;
    return s.str();
}
struct DirectoryLock {
    int fd;
    DirectoryLock(const fs::path &out, bool dry) : fd(-1) {
        if (dry)
            return;
        fs::create_directories(out);
        fd = open(out.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) != 0) {
            if (fd >= 0)
                close(fd);
            throw std::runtime_error("Cannot lock output directory");
        }
    }
    ~DirectoryLock() {
        if (fd >= 0)
            close(fd);
    }
};
struct Temp {
    fs::path path;
    explicit Temp(const fs::path &out) {
        auto name = (fs::absolute(out) / ".convert-XXXXXX").string();
        require(mkdtemp(name.data()) != nullptr, "Cannot create temporary directory");
        path = name;
    }
    ~Temp() {
        std::error_code ec;
        fs::remove_all(path, ec);
    }
};
bool pose(const J &item, Vec &values, bool fill) {
    if (!item.is_object())
        return false;
    int offset = 0;
    for (const auto &[key, count] : std::array<std::pair<const char *, int>, 5>{
             {{"body", 15}, {"left_arm", 7}, {"right_arm", 7}, {"left_ee", 6}, {"right_ee", 6}}}) {
        if (item.contains(key) && item.at(key).contains("qpos") && item.at(key).at("qpos").is_array()) {
            const auto &a = item.at(key).at("qpos");
            if (!fill && a.size() < static_cast<std::size_t>(count))
                return false;
            for (int j = 0; j < count && j < static_cast<int>(a.size()); ++j) {
                if (!a[j].is_number())
                    return false;
                const auto v = a[j].get<float>();
                if (!std::isfinite(v))
                    return false;
                values[offset + j] = v;
            }
        } else if (!fill)
            return false;
        offset += count;
    }
    return true;
}
struct Frame {
    fs::path image;
    Vec state{}, action{};
};
struct Episode {
    std::vector<Frame> frames;
    Size size{};
};

Episode load(const fs::path &dir, bool fill) {
    auto doc = J::parse(std::ifstream(dir / "data.json"), nullptr, false);
    if (!doc.is_object() || !doc.contains("data") || !doc.at("data").is_array())
        return {};
    const auto &items = doc.at("data");
    std::set<string> names;
    for (std::size_t i = 0; i < std::min<std::size_t>(items.size(), 5); ++i)
        if (items[i].contains("colors") && items[i].at("colors").is_object())
            for (const auto &it : items[i].at("colors").items())
                names.insert(it.key());
    if (names.empty())
        return {};
    string camera = names.count("color_0") ? "color_0" : *names.begin();
    for (auto &name : names) {
        string key = name;
        std::transform(key.begin(), key.end(), key.begin(), [](unsigned char c) { return std::tolower(c); });
        if (key.find("head") != string::npos) {
            camera = name;
            break;
        }
    }
    const auto base = fs::canonical(dir);
    Episode ep;
    for (const auto &item : items) {
        if (!item.contains("colors") || !item.at("colors").contains(camera) ||
            !item.at("colors").at(camera).is_string() || !item.contains("states") ||
            !item.contains("actions"))
            continue;
        Frame frame;
        if (!pose(item.at("states"), frame.state, fill) || !pose(item.at("actions"), frame.action, fill))
            continue;
        const fs::path ref = item.at("colors").at(camera).get<string>();
        if (ref.is_absolute() || ref.empty())
            continue;
        std::error_code ec;
        frame.image = fs::canonical(base / ref, ec);
        if (ec || !fs::is_regular_file(frame.image) ||
            frame.image.lexically_relative(base).begin()->string() == "..")
            continue;
        const auto bytes = fs::file_size(frame.image);
        if (bytes < 4 || bytes > 8 * 1024 * 1024)
            continue;
        string jpeg(bytes, '\0');
        if (!std::ifstream(frame.image, std::ios::binary)
                 .read(jpeg.data(), static_cast<std::streamsize>(bytes)))
            continue;
        Size dims;
        try {
            dims = g1::jpeg_size(jpeg);
        } catch (const std::invalid_argument &) {
            continue;
        }
        require(dims.first <= 8192 && dims.second <= 8192 && !(dims.first % 2 || dims.second % 2),
                "Invalid H.264 image size");
        if (ep.frames.empty())
            ep.size = dims;
        require(dims == ep.size, "Image dimensions changed within an episode");
        ep.frames.push_back(std::move(frame));
    }
    return ep;
}
void video(const Options &o, const Episode &ep, const fs::path &scratch) {
    std::size_t i = 0;
    for (const auto &row : ep.frames)
        fs::create_symlink(row.image, scratch / (pad(i++, 6) + ".jpg"));
    string rate = std::to_string(o.fps);
    std::vector<string> args{o.ffmpeg,
                             "-nostdin",
                             "-v",
                             "error",
                             "-xerror",
                             "-progress",
                             (scratch / "progress").string(),
                             "-framerate",
                             rate,
                             "-start_number",
                             "0",
                             "-i",
                             (scratch / "%06d.jpg").string(),
                             "-c:v",
                             "libx264",
                             "-pix_fmt",
                             "yuv420p",
                             "-r",
                             rate,
                             "-movflags",
                             "+faststart",
                             (scratch / "video.mp4").string()};
    std::vector<char *> argv;
    for (auto &s : args)
        argv.push_back(s.data());
    argv.push_back(nullptr);
    pid_t child;
    require(!posix_spawnp(&child, argv[0], nullptr, nullptr, argv.data(), environ), "Cannot start FFmpeg");
    int status = 0;
    pid_t rc;
    do {
        rc = waitpid(child, &status, 0);
    } while (rc < 0 && errno == EINTR);
    require(rc == child && WIFEXITED(status) && WEXITSTATUS(status) == 0, "FFmpeg failed");
    std::ifstream progress(scratch / "progress");
    std::size_t count = 0;
    for (string line; std::getline(progress, line);)
        if (line.compare(0, 6, "frame=") == 0)
            count = std::stoull(line.substr(6));
    require(count == ep.frames.size(), "Video frame count mismatch");
}
void ensure(const arrow::Status &status) { require(status.ok(), status.ToString()); }
template <class T> T result(arrow::Result<T> r) {
    ensure(r.status());
    return std::move(r).ValueUnsafe();
}
void parquet_file(const fs::path &dst, const Episode &ep, int fps, int index, std::int64_t base) {
    auto pool = arrow::default_memory_pool();
    auto s = std::make_shared<arrow::FloatBuilder>();
    auto a = std::make_shared<arrow::FloatBuilder>();
    arrow::ListBuilder states(pool, s), actions(pool, a);
    arrow::FloatBuilder time;
    arrow::Int64Builder frame, episode, global, task;
    arrow::BooleanBuilder done;
    for (std::size_t i = 0; i < ep.frames.size(); ++i) {
        const auto &row = ep.frames[i];
        ensure(states.Append());
        ensure(s->AppendValues(row.state.data(), 41));
        ensure(actions.Append());
        ensure(a->AppendValues(row.action.data(), 41));
        ensure(time.Append(static_cast<float>(i) / fps));
        ensure(frame.Append(i));
        ensure(episode.Append(index));
        ensure(global.Append(base + i));
        ensure(task.Append(0));
        ensure(done.Append(i + 1 == ep.frames.size()));
    }
    std::vector<std::shared_ptr<arrow::Array>> cols;
    std::vector<std::shared_ptr<arrow::Field>> fields;
    auto add = [&](const char *name, arrow::ArrayBuilder &builder) {
        cols.push_back(result(builder.Finish()));
        fields.push_back(arrow::field(name, cols.back()->type()));
    };
    add("observation.state", states);
    add("action", actions);
    add("timestamp", time);
    add("frame_index", frame);
    add("episode_index", episode);
    add("index", global);
    add("task_index", task);
    add("next.done", done);
    const auto table = arrow::Table::Make(arrow::schema(std::move(fields)), std::move(cols));
    auto out = result(arrow::io::FileOutputStream::Open(dst.string()));
    ensure(parquet::arrow::WriteTable(*table, pool, out, 65536));
    ensure(out->Close());
}
J metadata(const Options &o, Size size, int episodes, std::int64_t frames) {
    J names = J::array();
    for (string side : {"left_", "right_"})
        for (auto key : {"hip_pitch", "hip_roll", "hip_yaw", "knee", "ankle_pitch", "ankle_roll"})
            names.push_back(side + key);
    for (auto key : {"waist_yaw", "waist_roll", "waist_pitch"})
        names.push_back(key);
    for (string side : {"left_", "right_"})
        for (auto key : {"shoulder_pitch", "shoulder_roll", "shoulder_yaw", "elbow", "wrist_roll",
                         "wrist_pitch", "wrist_yaw"})
            names.push_back(side + key);
    for (string side : {"left_hand_", "right_hand_"})
        for (int j = 0; j < 6; ++j)
            names.push_back(side + std::to_string(j));
    J block{{"dtype", "float32"}, {"shape", {41}}, {"names", names}};
    J features{{"observation.state", block}, {"action", block}};
    for (string key : {"timestamp", "frame_index", "episode_index", "index", "task_index", "next.done"}) {
        auto dtype = key == "timestamp" ? "float32" : (key == "next.done" ? "bool" : "int64");
        features[key] = {{"dtype", dtype}, {"shape", {1}}, {"names", nullptr}};
    }
    auto [w, h] = size;
    features[video_key] = {{"dtype", "video"},
                           {"shape", {h, w, 3}},
                           {"names", {"height", "width", "channel"}},
                           {"info",
                            {{"video.fps", double(o.fps)},
                             {"video.height", h},
                             {"video.width", w},
                             {"video.channels", 3},
                             {"video.codec", "h264"},
                             {"video.pix_fmt", "yuv420p"},
                             {"video.is_depth_map", false}}}};
    return {{"codebase_version", "v2.1"},
            {"robot_type", o.robot},
            {"total_episodes", episodes},
            {"total_frames", frames},
            {"total_tasks", 1},
            {"chunks_size", chunk_size},
            {"fps", o.fps},
            {"splits", {{"train", "0:" + std::to_string(episodes)}}},
            {"data_path", "data/chunk-{episode_chunk:03d}/episode_{episode_index:06d}.parquet"},
            {"video_path", "videos/chunk-{episode_chunk:03d}/{video_key}/episode_{episode_index:06d}.mp4"},
            {"features", features}};
}
J modalities() {
    J group = J::object();
    int offset = 0;
    for (auto [name, count] : std::array<std::pair<const char *, int>, 7>{{{"left_leg", 6},
                                                                           {"right_leg", 6},
                                                                           {"waist", 3},
                                                                           {"left_arm", 7},
                                                                           {"right_arm", 7},
                                                                           {"left_hand", 6},
                                                                           {"right_hand", 6}}}) {
        group[name] = {{"start", offset}, {"end", offset + count}};
        offset += count;
    }
    return {{"state", group},
            {"action", group},
            {"video", {{"ego_view", {{"original_key", video_key}}}}},
            {"annotation", {{"human.task_description", {{"original_key", "task_index"}}}}}};
}
void replace(const fs::path &meta, const fs::path &tmp, const string &name, const string &text) {
    std::ofstream out;
    out.exceptions(std::ios::badbit | std::ios::failbit);
    out.open(tmp / name);
    out << text;
    out.close();
    fs::rename(tmp / name, meta / name);
}
int convert(const Options &o) {
    DirectoryLock lock(o.out, o.dry);
    auto meta = o.out / "meta";
    J source = J::object(), episodes = J::array();
    std::int64_t total = 0, new_frames = 0;
    Size dims{};
    if (fs::exists(meta / "episodes.jsonl")) {
        source = J::parse(std::ifstream(meta / "source_map.json"));
        std::ifstream file(meta / "episodes.jsonl");
        for (string line; std::getline(file, line);) {
            if (line.empty())
                continue;
            auto item = J::parse(line);
            require(item.at("episode_index") == episodes.size() && item.at("tasks") == J::array({o.task}),
                    "Episode order or task mismatch");
            total += item.at("length").get<std::int64_t>();
            episodes.push_back(item);
        }
        require(source.is_object() && source.size() == episodes.size(), "Source map mismatch");
        auto info = J::parse(std::ifstream(meta / "info.json"));
        require(info.at("fps") == o.fps && info.at("robot_type") == o.robot &&
                    info.at("total_frames") == total && info.at("total_episodes") == episodes.size(),
                "Inconsistent existing metadata");
        const auto &shape = info.at("features").at(video_key).at("shape");
        if (!episodes.empty())
            dims = {shape.at(1).get<int>(), shape.at(0).get<int>()};
    }
    std::vector<std::pair<unsigned long long, fs::path>> dirs;
    for (auto &entry : fs::directory_iterator(o.raw)) {
        string name = entry.path().filename().string();
        if (entry.is_directory() && !entry.is_symlink() && name.compare(0, 8, "episode_") == 0 &&
            name.size() > 8 && name.size() <= 20 && name.find_first_not_of("0123456789", 8) == string::npos)
            dirs.emplace_back(std::stoull(name.substr(8)), entry.path());
    }
    std::sort(dirs.begin(), dirs.end());
    int converted = 0;
    for (const auto &entry : dirs) {
        const auto &dir = entry.second;
        auto name = dir.filename().string();
        const bool known = source.contains(name);
        if (known && !o.force)
            continue;
        if (!fs::is_regular_file(dir / "data.json"))
            continue;
        Episode ep = load(dir, o.legacy_fill);
        if (ep.frames.size() < 10) {
            std::cerr << "Skipped " << name << " (under 10 complete frames)\n";
            continue;
        }
        if (!dims.first)
            dims = ep.size;
        require(dims == ep.size, "Dataset camera dimensions changed");
        const int index = known ? source.at(name).get<int>() : static_cast<int>(episodes.size());
        std::int64_t base = total;
        if (known) {
            require(episodes.at(index).at("length") == ep.frames.size(),
                    "Frame count changed. Use a new dataset.");
            base = 0;
            for (int i = 0; i < index; ++i)
                base += episodes.at(i).at("length").get<std::int64_t>();
        } else {
            episodes.push_back({{"episode_index", index}, {"tasks", {o.task}}, {"length", ep.frames.size()}});
            source[name] = index;
            total += ep.frames.size();
        }
        ++converted;
        new_frames += ep.frames.size();
        if (o.dry)
            continue;
        Temp tmp(o.out);
        auto chunk = "chunk-" + pad(index / chunk_size, 3), file = "episode_" + pad(index, 6);
        auto pq = o.out / "data" / chunk / (file + ".parquet");
        auto mp4 = o.out / "videos" / chunk / video_key / (file + ".mp4");
        require(known || (!fs::exists(pq) && !fs::exists(mp4)), "Existing output absent from source map");
        video(o, ep, tmp.path);
        parquet_file(tmp.path / "rows.parquet", ep, o.fps, index, base);
        fs::create_directories(pq.parent_path());
        fs::create_directories(mp4.parent_path());
        fs::create_directories(meta);
        fs::rename(tmp.path / "video.mp4", mp4);
        fs::rename(tmp.path / "rows.parquet", pq);
        string lines;
        for (const auto &row : episodes)
            lines += row.dump() + "\n";
        replace(meta, tmp.path, "episodes.jsonl", lines);
        replace(meta, tmp.path, "tasks.jsonl", J{{"task_index", 0}, {"task", o.task}}.dump() + "\n");
        replace(meta, tmp.path, "modality.json", modalities().dump(2));
        replace(meta, tmp.path, "source_map.json", source.dump(2));
        replace(meta, tmp.path, "info.json", metadata(o, dims, episodes.size(), total).dump(2));
    }
    std::cout << "EPISODES=" << (o.dry ? static_cast<std::size_t>(converted) : episodes.size())
              << " FRAMES=" << (o.dry ? new_frames : total) << '\n';
    if (!o.dry)
        std::cout << "OUT=" << o.out.string() << '\n';
    return 0;
}
} // namespace

int main(int argc, char **argv) try { return convert(parse(argc, argv)); } catch (const std::exception &e) {
    std::cerr << e.what() << '\n';
    return 1;
}
