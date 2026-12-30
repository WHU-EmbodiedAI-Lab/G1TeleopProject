#pragma once
#include "g1/net.hpp"
#include "g1/deepseek.hpp"
#include "g1/device.hpp"
#include "g1/storage.hpp"
#include <memory>

namespace g1 {
using CameraSource = std::function<Image(const std::string &)>;
class Runtime {
    struct State;
    std::unique_ptr<State> s;

  public:
    using Planner = DeepSeekAction (*)(const std::string &, double) noexcept;
    Runtime(const Json &cfg, Device &device, CameraSource camera, Storage &storage, bool managed,
            Planner plan = nullptr);
    ~Runtime();
    Routes routes();
    void image(const std::string &name, const Image &image);
    Reply api(const std::string &role, const std::string &action, const Json &body);
    bool restart_requested();
    void start();
    void stop();
};
} // namespace g1
