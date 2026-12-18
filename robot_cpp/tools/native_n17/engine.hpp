#pragma once
#include <array>
#include <memory>
#include <string>
#include <vector>

class StageC {
    struct Impl;
    std::unique_ptr<Impl> impl_;

  public:
    StageC(const std::string &path, const std::string &device);
    ~StageC();
    using State = std::array<float, 26>;
    using Actions = std::array<State, 40>;
    Actions infer(std::vector<unsigned char> &rgb, const State &normalized);
};
