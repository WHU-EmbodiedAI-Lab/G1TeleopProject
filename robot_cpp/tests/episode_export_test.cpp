#include "g1/episode_export.hpp"
#include <openssl/evp.h>
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <unistd.h>

using namespace g1;
namespace fs = std::filesystem;
namespace {
using std::string;
struct Folder {
    fs::path path;
    Folder() {
        auto name = (fs::temp_directory_path() / "g1-download-XXXXXX").string();
        assert(mkdtemp(name.data()));
        path = name;
    }
    ~Folder() { fs::remove_all(path); }
};
const string uuid = "01234567-89ab-4def-89ab-0123456789cd";
Json ready(string id, int created, string kind = "manual") {
    return {{"id", id}, {"kind", kind}, {"source", "mac"}, {"samples", 6},
            {"frames", {{"front", 2}, {"left", 1}, {"right", 1}}}, {"complete", true},
            {"duration", 1.75}, {"created", created}, {"private", "omitted from listing"}};
}
void put(const fs::path &file, const string &data) {
    std::ofstream f(file, std::ios::binary);
    f << data;
    assert(f);
}
string decode(const string &data) {
    if (data.empty())
        return {};
    string out(data.size(), '\0');
    auto n = EVP_DecodeBlock(reinterpret_cast<unsigned char *>(out.data()),
                             reinterpret_cast<const unsigned char *>(data.data()), int(data.size()));
    assert(n > 0);
    return out.substr(0, n - (data.back() == '=') - (data[data.size() - 2] == '='));
}
} // namespace

int main() {
    Folder temp;
    auto root = temp.path / "raw";
    EpisodeExport service(root.string());
    assert(service.list(Json::object()).second.at("items").empty());
    const auto dir = root / ("emergency_" + uuid);
    fs::create_directories(dir / "colors");
    const Json get{{"id", uuid}, {"file", 0}, {"offset", 0}};
    put(dir / "ready.json.partial", ready(uuid, 100, "emergency").dump());
    assert(service.read(get).first == 404);
    auto content = std::map<string, string>{
        {"ready.json", ready(uuid, 100, "emergency").dump()},
        {"sensors.jsonl", string(1024 * 1024 + 29, 'x')}, {"images.jsonl", ""},
        {"colors/000000_color_0.jpg", string(40, '\0')}, {"colors/000001_color_0.jpg", "front2"},
        {"colors/000000_color_1.jpg", "left"}, {"colors/000000_color_2.jpg", string(800001, '\xff')}};
    for (auto &[path, value] : content)
        put(dir / path, value);
    put(dir / "data.json", "do not export");
    put(dir / "colors/000002_color_0.jpg", "do not export");
    for (int i = 0; i < 40; ++i) {
        const auto sub = root / ("episode_" + std::to_string(i));
        fs::create_directory(sub);
        auto id = uuid;
        id.replace(0, 2, std::to_string(10 + i));
        put(sub / "ready.json", ready(id, i).dump());
    }
    const auto outside = temp.path / "other";
    fs::create_directory(outside);
    put(outside / "ready.json", ready(uuid, 205).dump());
    fs::create_directory_symlink(outside, root / "episode_9999");
    fs::create_directory(root / "episode_9998");
    fs::create_symlink(outside / "ready.json", root / "episode_9998/ready.json");
    fs::create_directory(root / "episode_9997");
    put(root / "episode_9997/ready.json", "{broken");
    fs::create_directory(root / "unrelated");
    put(root / "unrelated/ready.json", ready(uuid, 204).dump());
    auto first = service.list({{"page", 0}});
    assert(first.first == 200 && first.second["more"] && first.second.at("items").size() == 40);
    assert(first.second.at("items")[0].at("id") == uuid && !first.second.at("items")[0].contains("private"));
    auto second = service.list({{"page", 1}});
    assert(!second.second["more"] && second.second.at("items").size() == 1);
    assert(service.list({{"page", 2}}).second.at("items").empty());
    for (Json invalid : {Json(-1), Json(4.5), Json("0"), Json(true), Json(nullptr)}) {
        assert(service.list({{"page", invalid}}).first == 400);
        for (auto *k : {"file", "offset", "id"}) {
            auto b = get;
            b[k] = invalid;
            assert(service.read(b).first == 400);
        }
    }
    auto invalid = get;
    invalid["id"] = "../../other";
    assert(service.read(invalid).first == 400);
    invalid = get;
    invalid["path"] = "../other";
    assert(service.read(invalid).first == 400);
    invalid = get;
    invalid["file"] = 7;
    assert(service.read(invalid).first == 400);
    invalid = get;
    invalid["offset"] = 10000000;
    assert(service.read(invalid).first == 400);

    std::map<string, string> downloaded;
    auto cursor = get;
    size_t calls = 0;
    for (;;) {
        const auto [code, packet] = service.read(cursor);
        assert(code == 200 && packet.dump().size() < 1024 * 1024);
        assert(++calls < 20 && !packet.at("parts").empty());
        for (const auto &part : packet.at("parts")) {
            const auto path = part.at("path").get<string>();
            auto &data = downloaded[path];
            assert(part.at("offset") == data.size());
            assert(part.at("size") == content.at(path).size());
            data += decode(part.at("data"));
        }
        cursor["file"] = packet.at("next_file");
        cursor["offset"] = packet.at("next_offset");
        if (packet.at("done"))
            break;
    }
    assert(cursor.at("file") == 7 && cursor.at("offset") == 0);
    assert(downloaded == content && calls == 4);
    auto extra = get;
    extra["file"] = 3;
    fs::rename(dir / "colors", dir / "images");
    fs::create_directory_symlink(dir / "images", dir / "colors");
    assert(service.read(extra).first == 409);
    fs::remove(dir / "colors");
    fs::rename(dir / "images", dir / "colors");
    const auto jpeg = dir / "colors/000000_color_0.jpg";
    fs::remove(jpeg);
    fs::create_symlink(outside / "ready.json", jpeg);
    assert(service.read(extra).first == 409);
    fs::remove(jpeg);
    fs::create_hard_link(outside / "ready.json", jpeg);
    assert(service.read(extra).first == 409);
    fs::remove(dir / "ready.json");
    assert(service.read(get).first == 409);
    std::cout << "Export pagination, packed chunks, resume and path boundaries passed\n";
}
