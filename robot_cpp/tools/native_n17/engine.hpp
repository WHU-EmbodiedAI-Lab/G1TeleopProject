#pragma once
#include <array>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

class StageC {
    struct Impl;
    std::unique_ptr<Impl> impl_;

  public:
    StageC(const std::string &path, const std::string &device);
    ~StageC();
    // LibTorch only. The wire prompt has one visual placeholder. The checkpoint
    // determines the number of grids. Configure before the first inference.
    void set_prompt(const std::string &table, const std::vector<int64_t> &ids);
    using State = std::array<float, 26>;
    using Actions = std::array<State, 40>;
    // One 256x256 RGB frame, or three concatenated 448x256 RGB frames
    // (head, left wrist, right wrist).
    Actions infer(std::vector<unsigned char> &rgb, const State &normalized);
};
