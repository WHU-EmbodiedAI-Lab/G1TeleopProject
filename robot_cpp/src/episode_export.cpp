#include "g1/episode_export.hpp"
#include <openssl/evp.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace g1 {
namespace {
using std::string;
using View = std::string_view;
constexpr int flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW;
constexpr size_t pageSize = 40, byteLimit = 512 * 1024, partLimit = 64;
constexpr size_t metadataLimit = 64 * 1024;
constexpr std::array<const char *, 3> indexes{"ready.json", "sensors.jsonl", "images.jsonl"};
constexpr std::array<const char *, 3> cameras{"front", "left", "right"};

Reply reject(int code, const char *reason) { return {code, {{"error", reason}}}; }
struct File {
    int fd;
    explicit File(int f) : fd(f) {}
    File(const File &) = delete;
    File &operator=(const File &) = delete;
    ~File() {
        if (fd >= 0)
            ::close(fd);
    }
    Id size() const {
        struct stat st{};
        if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_uid != geteuid() ||
            st.st_size < 0 || Id(st.st_size) > max_id)
            throw std::runtime_error("record unavailable");
        return Id(st.st_size);
    }
    string slice(Id offset, size_t n) const {
        string bytes(n, '\0');
        size_t done = 0;
        while (done < n) {
            auto amount = pread(fd, bytes.data() + done, n - done, off_t(offset + done));
            if (amount < 0 && errno == EINTR)
                continue;
            if (amount <= 0)
                throw std::runtime_error("record truncated");
            done += size_t(amount);
        }
        return bytes;
    }
};

string encode(View bytes) {
    if (bytes.empty())
        return {};
    string data(4 * ((bytes.size() + 2) / 3) + 1, '\0');
    auto n = EVP_EncodeBlock(reinterpret_cast<unsigned char *>(data.data()),
                             reinterpret_cast<const unsigned char *>(bytes.data()), int(bytes.size()));
    if (n < 1)
        throw std::runtime_error("record encoding");
    data.resize(size_t(n));
    return data;
}

string uuid(View text) {
    if (text.size() != 36)
        return {};
    string id(text);
    for (size_t i = 0; i < text.size(); ++i) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (text[i] != '-')
                return {};
        } else if (text[i] >= 'A' && text[i] <= 'F')
            id[i] += 'a' - 'A';
        else if (!(text[i] >= 'a' && text[i] <= 'f') && !(text[i] >= '0' && text[i] <= '9'))
            return {};
    }
    return id;
}

bool allowed(View folder) {
    if (folder.substr(0, 5) == "live_")
        return !uuid(folder.substr(5)).empty();
    if (folder.substr(0, 10) == "emergency_")
        return !uuid(folder.substr(10)).empty();
    return folder.substr(0, 8) == "episode_" && folder.size() > 8 && folder.size() <= 20 &&
           folder.find_first_not_of("0123456789", 8) == View::npos;
}

bool count(const Json &value, Id max = max_id) {
    return value.is_number_integer() && value >= 0 && value.get<Id>() <= max;
}

struct Entry {
    string folder, id, kind, source;
    double created = 0, duration = 0;
    Id samples = 0;
    bool complete = false;
    std::array<Id, 3> frames{};

    Json metadata() const {
        return {{"id", id}, {"kind", kind}, {"source", source}, {"created", created},
                {"duration", duration}, {"samples", samples}, {"complete", complete},
                {"frames", {{"front", frames[0]}, {"left", frames[1]}, {"right", frames[2]}}}};
    }
    Id total() const { return indexes.size() + frames[0] + frames[1] + frames[2]; }
    // Each camera is numbered independently and densely from zero. No path
    // supplied in either a request or an episode JSON is ever opened.
    string filename(Id index) const {
        if (index < indexes.size())
            return indexes[index];
        index -= indexes.size();
        for (size_t i = 0; i < frames.size(); ++i) {
            if (index < frames[i]) {
                auto name = std::to_string(index);
                if (name.size() < 6)
                    name.insert(0, 6 - name.size(), '0');
                return name + "_color_" + std::to_string(i) + ".jpg";
            }
            index -= frames[i];
        }
        throw std::runtime_error("record index");
    }
};

std::optional<Entry> manifest(int dir, const string &folder, string &bytes) {
    if (dir < 0)
        return {};
    try {
        File ready(openat(dir, "ready.json", flags));
        const auto size = ready.size();
        if (size == 0 || size > metadataLimit)
            return {};
        bytes = ready.slice(0, size);
        const auto obj = Json::parse(bytes, nullptr, false);
        if (!obj.is_object())
            return {};
        Entry row;
        row.folder = folder;
        row.id = obj.at("id").get<string>();
        row.kind = obj.at("kind").get<string>();
        row.source = obj.at("source").get<string>();
        row.complete = obj.at("complete").get<bool>();
        row.created = obj.at("created").get<double>();
        row.duration = obj.at("duration").get<double>();
        const auto id = uuid(row.id);
        const bool emergency = folder.compare(0, 10, "emergency_") == 0;
        const bool live = folder.compare(0, 5, "live_") == 0;
        if (id.empty() || (emergency && uuid(View(folder).substr(10)) != id) ||
            (live && (uuid(View(folder).substr(5)) != id || row.source != "mac_live")) ||
            row.kind != (emergency ? "emergency" : live ? "live" : "manual") || row.source.size() > 64 ||
            row.created < 0 || row.duration < 0 || !count(obj.at("samples")))
            return {};
        row.samples = obj.at("samples").get<Id>();
        for (size_t i = 0; i < cameras.size(); ++i) {
            const auto &value = obj.at("frames").at(cameras[i]);
            if (!count(value, 1000000000000ULL))
                return {};
            row.frames[i] = value.get<Id>();
        }
        return row;
    } catch (const Json::exception &) {
        return {};
    } catch (const std::runtime_error &) {
        return {};
    }
}
} // namespace

struct EpisodeExport::Impl {
    const string path;
    std::mutex mutex;
    std::vector<Entry> catalog;
    explicit Impl(const string &raw) : path(raw) {}

    // Page zero starts a new snapshot. Reading the remaining pages does not
    // skip entries if a recording finishes between two requests.
    void refresh(int root) {
        File fd(openat(root, ".", flags | O_DIRECTORY));
        using Dir = std::unique_ptr<DIR, decltype(&closedir)>;
        Dir directory(fdopendir(fd.fd), closedir);
        if (!directory)
            throw std::runtime_error("record directory");
        fd.fd = -1; // transferred to DIR
        std::vector<Entry> rows;
        string scratch;
        for (;;) {
            errno = 0;
            auto item = readdir(directory.get());
            if (!item) {
                if (errno)
                    throw std::runtime_error("record listing");
                break;
            }
            if (!allowed(item->d_name))
                continue;
            File dir(openat(root, item->d_name, flags | O_DIRECTORY));
            if (auto row = manifest(dir.fd, item->d_name, scratch)) {
                if (rows.size() >= 65536)
                    throw std::runtime_error("record catalog capacity");
                rows.push_back(std::move(*row));
            }
        }
        std::sort(rows.begin(), rows.end(), [](const Entry &a, const Entry &b) {
            return a.created != b.created ? a.created > b.created : a.id < b.id;
        });
        catalog.swap(rows);
    }

    const Entry *lookup(int root, const string &id) {
        auto find = [&] {
            return std::find_if(catalog.begin(), catalog.end(), [&](const Entry &e) { return uuid(e.id) == id; });
        };
        auto it = find();
        if (it == catalog.end()) {
            refresh(root);
            it = find();
        }
        return it == catalog.end() ? nullptr : &*it;
    }
};

EpisodeExport::EpisodeExport(const string &path) : impl(std::make_unique<Impl>(path)) {}
EpisodeExport::~EpisodeExport() = default;

Reply EpisodeExport::list(const Json &body) try {
    if (!body.is_object() || (!body.empty() &&
        (body.size() != 1 || !body.contains("page") || !count(body.at("page")))))
        return reject(400, "invalid_fields");
    std::unique_lock lock(impl->mutex, std::try_to_lock);
    if (!lock)
        return reject(503, "recording_busy");
    File root(open(impl->path.c_str(), flags | O_DIRECTORY));
    if (root.fd < 0 && errno == ENOENT)
        return {200, {{"items", Json::array()}, {"more", false}}};
    if (root.fd < 0)
        return reject(503, "recordings_unavailable");
    const auto page = body.value("page", Id(0));
    if (page == 0 || impl->catalog.empty())
        impl->refresh(root.fd);
    auto &rows = impl->catalog;
    const Id first = page * pageSize;
    const auto end = std::min<Id>(first + pageSize, rows.size());
    Json items = Json::array();
    for (Id i = first; i < end; ++i)
        items.push_back(rows[i].metadata());
    return {200, {{"items", std::move(items)}, {"more", end < rows.size()}}};
} catch (const std::exception &) {
    return reject(503, "recordings_unavailable");
}

Reply EpisodeExport::read(const Json &body) try {
    if (!body.is_object() || body.size() != 3 || !body.contains("id") || !body["id"].is_string() ||
        !body.contains("file") || !count(body["file"]) || !body.contains("offset") || !count(body["offset"]))
        return reject(400, "invalid_fields");
    const auto id = uuid(body.at("id").get_ref<const string &>());
    if (id.empty())
        return reject(400, "invalid_fields");
    std::unique_lock lock(impl->mutex, std::try_to_lock);
    if (!lock)
        return reject(503, "recording_busy");
    File root(open(impl->path.c_str(), flags | O_DIRECTORY));
    if (root.fd < 0)
        return reject(404, "recording_not_found");
    const auto *record = impl->lookup(root.fd, id);
    if (!record)
        return reject(404, "recording_not_found");
    File dir(openat(root.fd, record->folder.c_str(), flags | O_DIRECTORY));
    string ready;
    const auto entry = manifest(dir.fd, record->folder, ready);
    if (!entry || entry->id != record->id || entry->frames != record->frames)
        return reject(409, "recording_changed");
    File colors(openat(dir.fd, "colors", flags | O_DIRECTORY));
    auto file = body.at("file").get<Id>(), offset = body.at("offset").get<Id>();
    if (file >= entry->total())
        return reject(400, "invalid_cursor");
    Json parts = Json::array();
    size_t remaining = byteLimit;
    while (remaining && parts.size() < partLimit && file < entry->total()) {
        const auto name = entry->filename(file);
        const bool jpeg = file >= indexes.size();
        const auto base = jpeg ? colors.fd : dir.fd;
        File fd(file ? openat(base, name.c_str(), flags) : -1);
        const Id size = file ? fd.size() : ready.size();
        if (offset > size || (offset == size && size > 0))
            return reject(400, "invalid_cursor");
        const auto n = size_t(std::min<Id>(remaining, size - offset));
        const auto data = file ? fd.slice(offset, n) : ready.substr(offset, n);
        parts.push_back({{"file", file}, {"path", jpeg ? "colors/" + name : name}, {"offset", offset},
                         {"size", size}, {"data", encode(data)}});
        remaining -= n;
        offset += n;
        if (offset == size) {
            offset = 0;
            ++file;
        }
    }
    return {200, {{"id", body.at("id")}, {"parts", std::move(parts)},
                  {"next_file", file}, {"next_offset", offset}, {"done", file == entry->total()}}};
} catch (const std::exception &) {
    return reject(409, "recording_unavailable");
}
} // namespace g1
