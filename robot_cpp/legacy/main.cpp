#include "legacy.hpp"
#include <algorithm>
#include <csignal>
#include <iostream>
#include <sys/stat.h>

namespace {
volatile std::sig_atomic_t halt = 0;
void stop(int) { halt = 1; }
bool quitting() { return halt != 0; }
} // namespace
int main(int argc, char *argv[]) {
    using namespace g1::legacy;
    umask(0077);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    try {
        if (argc != 2 && !(argc == 4 && string(argv[2]) == "--config"))
            throw Error(400, "usage: g1-legacy {panel|capture|discovery} [--config PATH]");
        const string mode = argv[1];
        const fs::path path = argc == 4 ? argv[3] : env("G1_CAPTURE_CONFIG", "/etc/g1-teleop/capture.json");
        auto config = Json::parse(readFile(path));
        if (config.contains("sensors_file") && mode == "capture") {
            if (config.contains("sensors"))
                throw Error(400, "choose one sensor configuration");
            config["sensors"] =
                Json::parse(readFile(path.parent_path() / config.at("sensors_file").get<string>()));
        }
        auto key = trim(readFile(config.at("token_file").get<string>()));
        if (key.size() < 16 ||
            !std::all_of(key.begin(), key.end(), [](unsigned char c) { return c > 32 && c < 127; }))
            throw Error(400, "invalid pairing credential");
        auto p = std::stoi(env("REC_WEB_PORT", "8090")), c = config.value("port", 8091);
        if (p < 0 || p > 65535 || c < 0 || c > 65535)
            throw Error(400, "invalid service port");
        if (mode == "discovery")
            discover(key, p, c, quitting);
        else {
            if (mode != "panel" && mode != "capture")
                throw Error(400, "unknown component");
            bool isPanel = mode == "panel";
            auto service = isPanel ? panel(config) : capture(config);
            loopHttp(*service, key, config.value("listen", "0.0.0.0"), isPanel ? p : c, quitting, isPanel);
        }
    } catch (const Error &e) {
        std::cerr << e.what() << '\n';
        return 1;
    } catch (...) {
        std::cerr << "check legacy service configuration, dependencies and storage\n";
        return 1;
    }
}
