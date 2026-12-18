#include "legacy.hpp"
#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <ctime>
#include <fcntl.h>
#include <mutex>
#include <regex>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>
#ifdef G1_LEGACY_ICU
#include <unicode/normalizer2.h>
#include <unicode/unistr.h>
#endif

namespace g1::legacy {
namespace {
const std::regex fileName("[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}");
const std::regex hashValue("[0-9a-f]{64}");
const std::regex offsetQuery("offset=[0-9]{1,19}");
void require(bool ok, int status, const string &reason) {
    if (!ok)
        throw Error(status, reason);
}
[[noreturn]] void ioError() {
    throw Error(errno == ENOSPC || errno == EDQUOT ? 507 : 503, "recording storage unavailable");
}
struct Fd {
    int fd;
    explicit Fd(int n) : fd(n) {
        if (n < 0)
            ioError();
    }
    ~Fd() { close(fd); }
    Fd(const Fd &) = delete;
    Fd &operator=(const Fd &) = delete;
    void writeAll(std::string_view data) {
        while (!data.empty()) {
            auto n = write(fd, data.data(), data.size());
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                ioError();
            data.remove_prefix(static_cast<size_t>(n));
        }
        if (fsync(fd))
            ioError();
    }
};
void syncDir(const fs::path &dir) {
    Fd owner(open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
    if (fsync(owner.fd))
        ioError();
}
void atomicJson(const fs::path &dest, const Json &data) {
    string name = (dest.parent_path() / ".writing-XXXXXX").string();
    Fd out(mkstemp(name.data()));
    try {
        out.writeAll(data.dump(2) + "\n");
        fs::rename(name, dest);
    } catch (...) {
        unlink(name.c_str());
        throw;
    }
    syncDir(dest.parent_path());
}
string utc(std::int64_t ns) {
    time_t sec = ns / 1000000000;
    struct tm tm{};
    gmtime_r(&sec, &tm);
    char date[48]{}, sub[32]{};
    strftime(date, sizeof date, "%Y-%m-%dT%H:%M:%S", &tm);
    std::snprintf(sub, sizeof sub, ".%09dZ", int(ns % 1000000000));
    return string(date) + sub;
}
string uuid(string id) {
    static const std::regex pattern(
        "[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}");
    if (id.size() > 2 && id.front() == '{' && id.back() == '}')
        id = id.substr(1, id.size() - 2);
    require(std::regex_match(id, pattern), 400, "invalid session UUID");
    id.erase(std::remove(id.begin(), id.end(), '-'), id.end());
    for (auto &c : id)
        if (c >= 'A' && c <= 'F')
            c += 'a' - 'A';
    for (auto p : {20, 16, 12, 8})
        id.insert(p, "-");
    return id;
}
string recordingName(string name) {
    name = trim(name);
#ifdef G1_LEGACY_ICU
    UErrorCode code = U_ZERO_ERROR;
    auto nfc = icu::Normalizer2::getNFCInstance(code);
    if (U_SUCCESS(code)) {
        icu::UnicodeString text, raw = icu::UnicodeString::fromUTF8(name);
        nfc->normalize(raw.trim(), text, code);
        if (U_SUCCESS(code)) {
            name.clear();
            text.toUTF8String(name);
        }
    }
#endif
    size_t points = 0;
    for (unsigned char c : name) {
        require(c >= 32 && c != 127 && c != '/' && c != '\\', 400, "invalid session name");
        if ((c & 0xc0) != 0x80)
            ++points;
    }
    require(!name.empty() && name.front() != '.' && name.size() <= 190 && points <= 80, 400,
            "invalid session name");
    return name;
}
Json metadata(const Json &request) {
    auto meta = request.value("metadata", Json::object());
    require(meta.is_object(), 400, "metadata must be a JSON object");
    return meta;
}
Json parseBody(const Request &request) {
    require(request.has_length, 411, "valid Content-Length required");
    require(request.data.size() <= maxJson, 413, "request too large");
    auto body = Json::parse(request.data);
    require(body.is_object(), 400, "expected JSON object");
    return body;
}
fs::path folder(const Json &row) { return row.at("path").get<string>(); }
void save(const Json &row) { atomicJson(folder(row) / "manifest.json", row); }
Json uploads(const Json &row) {
    auto path = folder(row) / "vision_pro";
    require(fs::is_directory(path) && !fs::is_symlink(path), 409, "invalid or missing Vision Pro directory");
    Json bytes = Json::object();
    for (auto &entry : fs::directory_iterator(path)) {
        const auto name = entry.path().filename().string();
        require(std::regex_match(name, fileName) && !entry.is_symlink() && entry.is_regular_file() &&
                    fs::hard_link_count(entry.path()) == 1,
                409, "unexpected entry in vision_pro");
        bytes[name] = entry.file_size();
    }
    return bytes;
}
Json view(Json row) {
    row["uploads"] = uploads(row);
    return row;
}
fs::path stateDirectory(const Json &cfg) {
    fs::path state = cfg.at("state_dir").get<string>();
    require(state.is_absolute() && state != "/", 400, "absolute state directory required");
    fs::create_directories(state);
    return state;
}

class Store final : public Service {
    Json cfg, host;
    std::vector<fs::path> roots;
    fs::path state, defaultRoot;
    Fd owner;
    std::mutex mu;
    std::uintmax_t minFree;
    std::int64_t lease, deadline = 0;
    string active;
    std::unique_ptr<Sensors> recorder;
    std::set<string> finalizing;
    fs::path index(const string &sid) const { return state / (sid + ".json"); }
    fs::path root(const string &name) const {
        fs::path path(name);
        require(path.is_absolute() && name.find('\0') == string::npos, 400, "root must be an absolute path");
        path = fs::weakly_canonical(path);
        for (const auto &r : roots)
            if (std::mismatch(r.begin(), r.end(), path.begin(), path.end()).first == r.end())
                return path;
        throw Error(403, "root is outside configured allowed_roots");
    }
    void checkFree(const fs::path &path, size_t extra = 0) const {
        auto free = fs::space(path).available;
        require(free >= minFree && free - minFree >= extra, 507,
                "insufficient free space on recording volume");
    }
    Json read(const string &sid) {
        auto file = index(sid);
        require(fs::exists(file), 404, "unknown session");
        auto registration = Json::parse(readFile(file));
        auto path = folder(registration);
        require(path == fs::weakly_canonical(path) && root(path.parent_path().string()) == path.parent_path(),
                409, "session storage is outside configured roots");
        auto manifest = path / "manifest.json";
        bool missing = !fs::exists(manifest);
        if (missing)
            require(fs::is_directory(path / "vision_pro") && registration.contains("initial"), 503,
                    "session storage unavailable; check its mount or directory");
        auto row = missing ? registration.at("initial") : Json::parse(readFile(manifest));
        require(folder(row) == path && row.at("id") == sid, 409, "session registration mismatch");
        auto stage = row.at("state");
        if (missing ||
            (active != sid && (stage == "starting" || stage == "recording" || stage == "stopping"))) {
            row["state"] = "uploading";
            row["recovered_unix_ns"] = unixTime();
            row["issues"].push_back(missing
                                        ? "session manifest missing; retained available files"
                                        : "robot recording process interrupted; actual stop time unknown");
            save(row);
        }
        return row;
    }
    void renew(Json &row) {
        deadline = mono() + lease * 1000000000;
        row["last_heartbeat_unix_ns"] = unixTime();
    }
    Json get(const string &sid) {
        auto row = read(sid);
        if (sid == active && recorder)
            row["sensors"] = recorder->status();
        return view(row);
    }
    Json start(const Json &request) {
        auto sid = uuid(request.at("id").get<string>());
        auto name = recordingName(request.at("name").get<string>());
        auto path = root(!request.contains("root") || request.at("root") == "" || request.at("root").is_null()
                             ? defaultRoot.string()
                             : request.at("root").get<string>());
        auto meta = metadata(request);
        if (fs::exists(index(sid))) {
            auto row = read(sid);
            require(row["name"] == name && folder(row).parent_path() == path, 409,
                    "UUID already belongs to a different recording");
            return view(row);
        }
        require(active.empty(), 409, "another session is recording");
        fs::create_directories(path);
        checkFree(path);
        auto now = unixTime();
        auto date = utc(now), prefix = date;
        prefix.erase(
            std::remove_if(prefix.begin(), prefix.end(), [](char c) { return c == ':' || c == '-'; }),
            prefix.end());
        auto dir = path / (prefix + "_" + name + "_" + sid.substr(0, 8));
        require(fs::create_directory(dir), 409, "recording directory already exists");
        fs::create_directory(dir / "vision_pro");
        fs::create_directory(dir / "robot");
        Json row = {{"protocol", 1},
                    {"id", sid},
                    {"name", name},
                    {"path", dir.string()},
                    {"state", "starting"},
                    {"started_unix_ns", now},
                    {"started_utc", date},
                    {"started_monotonic_ns", mono()},
                    {"server", host},
                    {"metadata", meta},
                    {"sensors", Json::object()},
                    {"issues", Json::array()},
                    {"lease_seconds", lease}};
        syncDir(path);
        syncDir(dir);
        atomicJson(index(sid), {{"path", dir.string()}, {"initial", row}});
        try {
            save(row);
            recorder = sensors(dir / "robot", cfg.value("sensors", Json::object()));
            row["sensors"] = recorder->status();
            row["state"] = "recording";
            renew(row);
            save(row);
            active = sid;
        } catch (...) {
            recorder.reset();
            row["state"] = "uploading";
            row["stopped_unix_ns"] = unixTime();
            row["issues"].push_back("sensor start failed");
            save(row);
            throw;
        }
        return view(row);
    }
    string expired() const {
        return "Vision Pro heartbeat expired after " + std::to_string(lease) + " seconds";
    }
    Json stop(const string &sid, const string &reason = {}) {
        auto row = read(sid);
        if (row["state"] == "uploading" || row["state"] == "finished")
            return view(row);
        require(sid == active && recorder, 409, "no recorder owns this session");
        auto now = unixTime();
        row.update({{"state", "stopping"},
                    {"stopped_unix_ns", now},
                    {"stopped_utc", utc(now)},
                    {"stopped_monotonic_ns", mono()}});
        if (!reason.empty())
            row["issues"].push_back(reason);
        try {
            save(row);
        } catch (const std::exception &) {
        }
        try {
            row["sensors"] = recorder->stop();
        } catch (...) {
            row["issues"].push_back("sensor shutdown failed");
            save(row);
            throw Error(503, "sensor shutdown failed; retry stop or restart the service");
        }
        row["state"] = "uploading";
        save(row);
        recorder.reset();
        active.clear();
        return view(row);
    }
    Json heartbeat(const string &sid) {
        auto row = read(sid);
        if (row["state"] == "recording") {
            if (mono() >= deadline)
                return stop(sid, expired());
            renew(row);
            row["sensors"] = recorder->status();
            save(row);
        }
        return view(row);
    }
    Json upload(const string &sid, const string &name, uint64_t offset, const string &data) {
        require(std::regex_match(name, fileName) && data.size() <= maxChunk, 400,
                "invalid upload name, offset or size");
        auto row = read(sid);
        require(!finalizing.count(sid) && (row["state"] == "recording" || row["state"] == "uploading"), 409,
                "session is closed to uploads");
        auto inventory = uploads(row);
        auto newFile = !inventory.contains(name);
        require(!newFile || inventory.size() < 256, 400, "too many uploaded files");
        auto bytes = inventory.value(name, uint64_t{0});
        require(offset <= bytes, 409, "offset leaves a gap; resume at " + std::to_string(bytes));
        auto path = folder(row) / "vision_pro" / name;
        auto overlap = std::min<uint64_t>(data.size(), bytes - offset);
        if (newFile || data.size() > overlap)
            checkFree(path.parent_path(), data.size() - overlap);
        Fd f(open(path.c_str(), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600));
        if (lseek(f.fd, static_cast<off_t>(offset), SEEK_SET) < 0)
            ioError();
        string existing(overlap, '\0');
        size_t total = 0;
        while (total < overlap) {
            auto n = ::read(f.fd, existing.data() + total, overlap - total);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                ioError();
            total += static_cast<size_t>(n);
        }
        require(data.compare(0, overlap, existing) == 0, 409, "chunk conflicts with existing bytes");
        f.writeAll(std::string_view(data).substr(overlap));
        if (newFile)
            syncDir(path.parent_path());
        return {{"size", std::max<uint64_t>(bytes, offset + data.size())}};
    }
    Json finish(const string &sid, const Json &request, std::unique_lock<std::mutex> &lock) {
        auto expected = request.at("files"), meta = metadata(request);
        require(expected.is_object() && expected.size() <= 256, 400, "files must be a file inventory");
        Json sizes = Json::object();
        for (auto &[name, spec] : expected.items()) {
            require(std::regex_match(name, fileName) && spec.is_object() &&
                        spec.at("size").is_number_unsigned() &&
                        std::regex_match(spec.at("sha256").get<string>(), hashValue),
                    400, "invalid file inventory");
            sizes[name] = spec.at("size");
        }
        auto row = read(sid);
        if (row["state"] == "finished") {
            require(row["files"] == expected, 409, "session already finalized with a different inventory");
            return view(row);
        }
        require(row["state"] == "uploading", 409, "stop the session before finalizing");
        require(uploads(row) == sizes, 409, "uploaded names or sizes do not match final inventory");
        require(finalizing.insert(sid).second, 409, "inventory verification in progress");
        // Reserve just this recording while hashing. Keep heartbeats for a
        // concurrent new session responsive even for very large archives.
        lock.unlock();
        try {
            for (auto &[name, spec] : expected.items())
                require(same(sha256(folder(row) / "vision_pro" / name), spec.at("sha256").get<string>()), 409,
                        "SHA-256 mismatch for " + name);
        } catch (...) {
            lock.lock();
            finalizing.erase(sid);
            throw;
        }
        lock.lock();
        finalizing.erase(sid);
        auto streams = row["sensors"].value("streams", Json::object());
        if (streams.empty())
            row["issues"].push_back("no robot streams captured");
        for (auto &[name, details] : streams.items()) {
            if (details["state"] == "complete")
                continue;
            string issue = details["error"].is_string() ? details["error"].get<string>()
                                                        : details["state"].get<string>();
            row["issues"].push_back("robot/" + name + ": " + issue);
        }
        if (expected.empty() || meta.value("capture_complete", Json(nullptr)) != true)
            row["issues"].push_back("Vision Pro capture incomplete; see final_metadata");
        auto now = unixTime();
        row.update({{"state", "finished"},
                    {"finished_unix_ns", now},
                    {"finished_utc", utc(now)},
                    {"completeness", row["issues"].empty() ? "complete" : "partial"},
                    {"files", expected},
                    {"final_metadata", meta}});
        save(row);
        return view(row);
    }

  public:
    explicit Store(const Json &config)
        : cfg(config), state(stateDirectory(config)),
          owner(open((state / ".lock").c_str(), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600)) {
        require(!flock(owner.fd, LOCK_EX | LOCK_NB), 409, "another capture service owns state_dir");
        for (auto &r : cfg.at("allowed_roots")) {
            fs::path p = r.get<string>();
            require(p.is_absolute() && fs::weakly_canonical(p) != "/", 400, "invalid recording root");
            roots.push_back(fs::weakly_canonical(p));
        }
        defaultRoot = root(cfg.at("default_root").get<string>());
        auto minimum = cfg.value("min_free_bytes", int64_t{256 * 1024 * 1024});
        lease = cfg.value("lease_seconds", int64_t{45});
        require(minimum >= 0 && lease >= 10 && lease <= INT32_MAX, 400, "invalid lease or capacity");
        minFree = minimum;
        struct utsname sys{};
        uname(&sys);
        auto t = time(nullptr);
        struct tm tm{};
        localtime_r(&t, &tm);
        char zone[64]{};
        strftime(zone, sizeof zone, "%Z", &tm);
        host = {{"hostname", sys.nodename}, {"machine", sys.machine},
                {"system", sys.sysname},    {"kernel", sys.release},
                {"timezone", zone},         {"inventory", cfg.value("robot_metadata", Json::object())}};
        for (auto &entry : fs::directory_iterator(state))
            if (entry.path().extension() == ".json")
                try {
                    read(uuid(entry.path().stem().string()));
                } catch (const std::exception &) {
                }
    }
    ~Store() override {
        if (!active.empty())
            try {
                stop(active, "robot recording stopped during service shutdown");
            } catch (...) {
            }
    }
    void checkpoint() override {
        std::lock_guard lock(mu);
        if (active.empty())
            return;
        auto row = read(active);
        if (row["state"] == "stopping")
            stop(active);
        else if (mono() >= deadline)
            stop(active, expired());
        else if (fs::space(folder(row)).available < minFree)
            stop(active, "robot recording stopped before the volume ran out of space");
        else {
            row["sensors"] = recorder->status();
            row["last_sample_status_unix_ns"] = unixTime();
            save(row);
        }
    }
    Reply dispatch(const Request &q) override {
        auto pos = q.target.find('?');
        auto path = q.target.substr(0, pos);
        auto query = pos == string::npos ? "" : q.target.substr(pos + 1);
        if (q.method == "GET" && path == "/v1/time")
            return Json{{"unix_ns", unixTime()}, {"monotonic_ns", mono()}};
        std::unique_lock lock(mu);
        try {
            if (q.method == "GET" && path == "/v1/status")
                return Json{{"protocol", 1},
                            {"unix_ns", unixTime()},
                            {"active", active.empty() ? Json(nullptr) : get(active)},
                            {"default_root", defaultRoot.string()},
                            {"allowed_roots", roots}};
            if (q.method == "POST" && path == "/v1/sessions")
                return start(parseBody(q));
            auto parts = split(path, '/');
            require(parts.size() >= 4 && parts[0].empty() && parts[1] == "v1" && parts[2] == "sessions", 404,
                    "unknown endpoint");
            auto sid = uuid(parts[3]);
            if (q.method == "GET" && parts.size() == 4)
                return get(sid);
            if (q.method == "POST" && parts.size() == 5) {
                if (parts[4] == "finish")
                    return finish(sid, parseBody(q), lock);
                if (!q.data.empty())
                    parseBody(q);
                if (parts[4] == "stop")
                    return stop(sid);
                if (parts[4] == "heartbeat")
                    return heartbeat(sid);
            }
            if (q.method == "PUT" && parts.size() == 6 && parts[4] == "files") {
                require(q.has_length, 411, "valid Content-Length required");
                require(std::regex_match(query, offsetQuery), 400, "provide a nonnegative byte offset");
                return upload(sid, parts[5], std::stoull(query.substr(7)), q.data);
            }
            throw Error(404, "unknown endpoint");
        } catch (const Json::exception &) {
            throw Error(400, "invalid JSON or fields");
        }
    }
};
} // namespace
std::unique_ptr<Service> capture(const Json &cfg) { return std::make_unique<Store>(cfg); }
} // namespace g1::legacy
