// Test-only replay host. There is no production Device, Cameras, IPC or external
// network binding. Process lifetime and temporary credentials belong to the test.
#include "g1/cameras.hpp"
#include "g1/http.hpp"
#include "g1/runtime.hpp"

#include <atomic>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <mutex>
#include <stdexcept>
#include <thread>

namespace {
namespace fs = std::filesystem;
using namespace g1;
class Replay final : public Device {
    Reading sample;
    std::mutex guard;
    bool activated = false;

  public:
    std::atomic<unsigned> writes{0};
    explicit Replay(const Json &data) {
        sample.body.joints = data.at("body").at("q").get<std::array<double, 29>>();
        std::copy_n(sample.body.joints->begin() + 15, 14, sample.body.q.begin());
        if (!valid_arm(sample.body.q))
            throw std::runtime_error("Invalid replay arm state");
        sample.body.rpy = data.at("body").at("rpy").get<std::array<double, 3>>();
        sample.body.battery = 50.; // Synthetic battery, not a measurement.
        sample.fingers = {data.at("left").at("q").get<Fingers>(), data.at("right").at("q").get<Fingers>()};
    }
    bool simulation() const override { return true; }
    std::optional<Reading> poll() override {
        std::lock_guard<std::mutex> lock(guard);
        // Each poll emits a new *simulated* sample of the static fixture.
        sample.body.stamp = monotonic();
        sample.hand_stamp.fill(sample.body.stamp);
        return sample;
    }
    bool prepare(const std::function<bool()> &authorized) override { return authorized(); }
    bool activate() override {
        std::lock_guard<std::mutex> lock(guard);
        activated = true;
        return true;
    }
    bool write(Output &out, WriteTrace &) override {
        std::lock_guard<std::mutex> lock(guard);
        if (!activated || !valid_arm(out.q))
            return false;
        sample.body.q = out.q;
        std::copy(out.q.begin(), out.q.end(), sample.body.joints->begin() + 15);
        if (out.hands)
            sample.fingers = *out.hands;
        ++writes;
        return true;
    }
};
} // namespace
int main() try {
    using namespace g1;
    std::string line;
    if (!std::getline(std::cin, line))
        return 1;
    auto setup = Json::parse(line);
    fs::path dir = setup.at("dir").get<std::string>();
    fs::path archive = setup.at("archive").get<std::string>();
    if (dir.filename().string().find("g1-replay-") != 0 || !fs::is_regular_file(dir / "fixture-only"))
        throw std::runtime_error("Expected an ephemeral fixture directory");
    auto auth = load_tokens(dir.string());
    Replay replay(Json::parse(std::ifstream(archive / "state.json")));
    using Photos = std::map<std::string, std::shared_ptr<const Bytes>>;
    Photos full;
    std::map<PreviewQuality, Photos> previews;
    for (const auto &[name, file] : {std::pair{"front", "front.jpg"}, std::pair{"left", "usb-2.1.2.jpg"},
                                     std::pair{"right", "usb-2.1.4.jpg"}}) {
        std::ifstream image(archive / file, std::ios::binary);
        if (!image && std::string(name) != "front")
            continue;
        Bytes jpeg(std::istreambuf_iterator<char>(image), {});
        for (auto quality : {PreviewQuality::legacy, PreviewQuality::smooth, PreviewQuality::balanced,
                             PreviewQuality::detail})
            previews[quality][name] = std::make_shared<const Bytes>(resized_preview(jpeg, quality));
        full[name] = std::make_shared<const Bytes>(std::move(jpeg));
    }
    std::atomic<unsigned> front_reads{0}, left_reads{0}, right_reads{0}, other_camera_reads{0};
    auto read = [&](const Photos &images, const std::string &name) {
        if (name == "front")
            ++front_reads;
        else if (name == "left")
            ++left_reads;
        else if (name == "right")
            ++right_reads;
        else
            ++other_camera_reads;
        auto found = images.find(name);
        return found == images.end() ? Image{} : Image{monotonic(), found->second};
    };
    CameraSource camera = [&](const std::string &name) {
        if (name == "full" || name == "left_full" || name == "right_full")
            return read(full, name == "full" ? "front" : name.substr(0, name.size() - 5));
        return read(previews.at(PreviewQuality::legacy), name);
    };
    bool peer = setup.value("vision_peer", false);
    Json cfg{{"bind", "127.0.0.1"},
             {"vision_ip", peer ? "192.0.2.10" : "127.0.0.1"},
             {"vision_independent", setup.value("vision_independent", true)},
             {"mac_stop_only", setup.value("mac_stop_only", true)},
             {"monitor_ip", ""},
             {"usb_dir", dir.string()},
             {"vuer_cert", (dir / "cert.pem").string()},
             {"vuer_key", (dir / "key.pem").string()},
             {"ipc", false},
             {"raw_dir", (dir / "raw").string()},
             {"dataset_dir", (dir / "dataset").string()},
             {"task", "offline fixture"},
             {"converter", ""},
             {"assets", setup.at("assets")},
             {"n17_enabled", true},
             {"n17_stats", setup.at("n17_stats")}};
    for (auto key : {"vuer_port", "usb_port", "launcher_port"})
        cfg[key] = setup.at(key);
    if (setup.contains("previous_boot_id")) {
        // A fresh install has no home. Simulate an earlier startup with its
        // own boot UUID, then let Runtime capture a new steady pose as usual.
        Storage prior(dir.string(), auth.first, setup.at("previous_boot_id"));
        if (!prior.home().is_null())
            throw std::runtime_error("Expected a fresh fixture");
    }
    Storage storage(dir.string(), auth.first, setup.at("boot_id"));
    Runtime app(cfg, replay, camera, storage, false);
    auto routes = app.routes();
    routes.preview = [&](const auto &name, int, PreviewQuality quality) {
        return read(previews.at(quality), name);
    };
    if (peer) {
        // Only for the positive authorization test. The real listener remains
        // loopback-only and production code still rejects loopback commands.
        auto handler = routes.launcher;
        routes.launcher = [handler](const auto &method, const auto &path, const auto &from,
                                    const auto &headers) {
            return handler(method, path, from == "127.0.0.1" ? "192.0.2.10" : from, headers);
        };
    }
    cfg["vision_ip"] = "127.0.0.1"; // WSS always checks the real loopback peer.
    std::mutex results;
    int assessed = 0;
    double error = 0;
    HttpServer api(
        auth.first, auth.second,
        [&](const auto &role, const auto &action, const Json &body) {
            auto response = app.api(role, action, body);
            if (action == "n17_prediction" && response.first == 200) {
                std::lock_guard<std::mutex> lock(results);
                if (setup.contains("reference")) {
                    for (int i = 0; i < 16; ++i)
                        for (int j = 0; j < 26; ++j)
                            error =
                                std::max(error, std::abs(body.at("actions").at(i).at(j).get<double>() -
                                                         setup.at("reference").at(i).at(j).get<double>()));
                }
                ++assessed;
            }
            return response;
        },
        0);
    app.start();
    {
        Network network(cfg, std::move(routes));
        api.start();
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        std::cout << Json{{"port", api.port()}, {"simulation", true}}.dump() << std::endl;
        std::getline(std::cin, line);
        api.stop();
    }
    app.stop();
    std::cout << Json{{"writes", replay.writes.load()},
                      {"assessed", assessed},
                      {"max_abs_error_rad", error},
                      {"front_reads", front_reads.load()},
                      {"left_reads", left_reads.load()},
                      {"right_reads", right_reads.load()},
                      {"other_camera_reads", other_camera_reads.load()}}
                     .dump()
              << std::endl;
    return 0;
} catch (const std::exception &e) {
    std::cerr << "Replay fixture failed: " << e.what() << '\n';
    return 1;
}
