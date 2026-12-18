#include "g1/episode.hpp"
#include "g1/jpeg_size.hpp"
#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <unistd.h>

using J = nlohmann::json;
namespace fs = std::filesystem;

namespace {
struct Temp {
    fs::path dir;
    Temp() {
        auto root = (fs::temp_directory_path() / "g1-writer-XXXXXX").string();
        if (!mkdtemp(root.data()))
            throw std::runtime_error("mkdtemp");
        dir = root;
    }
    ~Temp() {
        std::error_code ec;
        fs::remove_all(dir, ec);
    }
};
void check(bool value) {
    if (!value)
        throw std::runtime_error("Episode regression failed");
}
void wait_for_flush(g1::EpisodeWriter &w) {
    for (int i = 0; i < 500; ++i) {
        if (!w.status().at("flushing"))
            return;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    throw std::runtime_error("flush timeout");
}
} // namespace
int main(int argc, char **argv) try {
    Temp tmp;
    const bool export_fixture = argc == 3;
    fs::path output = export_fixture ? fs::path(argv[1]) : tmp.dir;
    // Minimal SOF header for the byte-preservation test. The optional integration
    // test supplies a decodable JPEG generated in a temporary directory.
    const unsigned char bytes[] = {255, 216, 255, 192, 0, 11, 8, 0, 24, 0, 32, 1, 1, 17, 0, 255, 217};
    std::string jpeg(reinterpret_cast<const char *>(bytes), sizeof(bytes));
    if (export_fixture) {
        std::ifstream src(argv[2], std::ios::binary);
        jpeg.assign(std::istreambuf_iterator<char>(src), std::istreambuf_iterator<char>());
    }
    auto dims = g1::jpeg_size(jpeg);
    J pose;
    int value = 0;
    for (auto part : {"body", "left_arm", "right_arm", "left_ee", "right_ee"}) {
        int size =
            std::string(part) == "body" ? 15 : (std::string(part).find("_ee") != std::string::npos ? 6 : 7);
        for (int k = 0; k < size; ++k)
            pose[part]["qpos"].push_back(value++ / 100.);
    }
    J frame{{"states", pose}, {"actions", pose}};
    {
        g1::EpisodeWriter writer(output.string(), 30);
        check(!writer.stop() && !writer.append(frame, jpeg));
        check(writer.start("测试任务") && !writer.start("duplicate"));
        check(!writer.append(nullptr, jpeg) && !writer.append(frame, ""));
        for (int i = 0; i < 12; ++i)
            check(writer.append(frame, jpeg));
        check(writer.stop() && !writer.stop());
        wait_for_flush(writer);
        auto status = writer.status();
        check(!status.at("recording") && status.at("frames") == 12 && status.at("dropped") == 2 &&
              status.at("error") == "");
        check(writer.start("second"));
        for (int i = 0; i < 10; ++i)
            check(writer.append(frame, jpeg));
        // Destruction must drain the queue and finalize the open episode.
    }
    const auto first = output / "episode_0000";
    auto doc = J::parse(std::ifstream(first / "data.json"));
    check(doc.at("data").size() == 12 && doc.at("info").at("image").at("width") == dims.first);
    check(doc.at("data")[11].at("idx") == 11 && doc.at("text").at("goal") == "测试任务");
    check(fs::file_size(first / "colors/000011_color_0.jpg") == jpeg.size());
    check(!fs::exists(first / "data.json.partial"));
    check(J::parse(std::ifstream(output / "episode_0001/data.json")).at("data").size() == 10);
    g1::EpisodeWriter failure((tmp.dir / "failure").string());
    check(failure.start("bad JPEG") && failure.append(frame, std::string("\xff\xd8zz", 4)));
    failure.stop();
    wait_for_flush(failure);
    check(failure.status().at("error") == "episode_write_failed");
    check(!fs::exists(tmp.dir / "failure/episode_0000/data.json"));
    const auto recovery = tmp.dir / "recovery";
    {
        g1::EpisodeWriter writer(recovery.string());
        check(writer.start("no frames") && writer.stop());
        wait_for_flush(writer);
        auto status = writer.status();
        check(!status.at("recording") && !status.at("flushing") && status.at("frames") == 0 &&
              status.at("dropped") == 0 && status.at("error") == "episode_empty");
        check(!fs::exists(recovery / "episode_0000/data.json"));
        check(fs::is_regular_file(recovery / "episode_0000/data.json.partial"));
        check(writer.start("all frames rejected") && !writer.append(frame, "") && writer.stop());
        wait_for_flush(writer);
        status = writer.status();
        check(status.at("frames") == 0 && status.at("dropped") == 1 && status.at("error") == "episode_empty");
        check(!fs::exists(recovery / "episode_0001/data.json"));
        check(writer.start("recovered") && writer.append(frame, jpeg) && writer.stop());
        wait_for_flush(writer);
        status = writer.status();
        check(status.at("frames") == 1 && status.at("dropped") == 0 && status.at("error") == "");
        auto saved = J::parse(std::ifstream(recovery / "episode_0002/data.json"));
        check(saved.at("data").size() == 1 && saved.at("info").at("image").at("fps") == 30);
        check(writer.start("empty at shutdown"));
    }
    check(!fs::exists(recovery / "episode_0003/data.json"));
    check(fs::is_regular_file(recovery / "episode_0003/data.json.partial"));
    std::cout << "Episode writer checks passed\n";
    return 0;
} catch (const std::exception &e) {
    std::cerr << e.what() << '\n';
    return 1;
}
