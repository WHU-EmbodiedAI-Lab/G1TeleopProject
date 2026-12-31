#pragma once
#include "g1/control.hpp"
#include "g1/preview.hpp"
#include <memory>
#include <vector>

namespace g1 {
using Bytes = std::vector<uint8_t>;
struct Image {
    double stamp = 0;
    std::shared_ptr<const Bytes> jpeg;
};
struct Routes {
    std::function<Reply(const std::string &, const std::string &, const std::string &, const Json &)>
        launcher;
    std::function<void(Json)> event;
    // An incoming socket may be denied. An already lost pose stream cannot
    // be denied and must still trigger the discontinuity protections.
    std::function<bool()> try_replace_tracking;
    std::function<void()> replace_tracking;
    std::function<Image(const std::string &)> frame;
    std::function<Json(const std::string &)> command;
    std::function<Json()> heartbeat;
    std::function<Image(const std::string &, int, PreviewQuality)> preview;
};
class Network {
    struct Impl;
    std::unique_ptr<Impl> impl;

  public:
    static void check(const Json &config);
    Network(const Json &config, Routes routes);
    ~Network();
    Network(const Network &) = delete;
    Network &operator=(const Network &) = delete;
};
} // namespace g1
