#pragma once

#include "engine.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <stdexcept>
#include <string_view>
#include <vector>

// Keep these checks independent of CUDA so a CPU-only build can exercise the same
// contract used before binding any device addresses.
namespace stage_c_trt {
constexpr std::size_t image_values = 256 * 256 * 3;
constexpr std::size_t state_values = 132;
constexpr std::size_t action_values = 40 * 26;
static_assert(sizeof(float) == 4 && StageC::State{}.size() == 26 && StageC::Actions{}.size() == 40);

using Dimensions = std::vector<std::int64_t>;
struct Tensor {
    std::string_view name;
    bool input;
    Dimensions shape;
    Dimensions strides;
    bool fp32;
    bool on_device;
    bool linear;
    bool shape_io;
    int vectorized_axis;
    int components;
    int component_bytes;
};

inline void validate(const std::vector<Tensor> &tensors) {
    if (tensors.size() != 3)
        throw std::runtime_error("Expected exactly three Stage C I/O tensors");
    unsigned seen = 0;
    for (const auto &t : tensors) {
        unsigned slot;
        Dimensions shape;
        if (t.name == "image") {
            slot = 1;
            shape = {1, 256, 256, 3};
        } else if (t.name == "state") {
            slot = 2;
            shape = {1, 1, 132};
        } else if (t.name == "actions") {
            slot = 4;
            shape = {1, 40, 26};
        } else {
            throw std::runtime_error("Unknown Stage C tensor name");
        }
        if (seen & slot)
            throw std::runtime_error("Duplicate Stage C tensor");
        seen |= slot;
        if (t.input != (slot != 4) || t.shape != shape || t.strides.size() != shape.size())
            throw std::runtime_error("Unexpected Stage C I/O direction, shape or rank");
        if (!t.fp32 || !t.on_device || !t.linear || t.shape_io || t.vectorized_axis != -1 ||
            t.components != 1 || t.component_bytes != 4)
            throw std::runtime_error("Stage C requires linear FP32 CUDA execution tensors");
        std::int64_t stride = 1;
        for (auto i = shape.size(); i > 0; --i) {
            if (t.strides[i - 1] != stride)
                throw std::runtime_error("Stage C tensors must use contiguous C-order strides");
            stride *= shape[i - 1];
        }
    }
}

inline void prepare(const std::vector<unsigned char> &rgb, const StageC::State &state, float *image_buffer,
                    float *state_buffer) {
    if (rgb.size() != image_values)
        throw std::invalid_argument("Expected 256 by 256 RGB image");
    for (const float v : state)
        if (!(v >= -1 && v <= 1))
            throw std::invalid_argument("Invalid normalized Stage C state");
    // The exported graph owns image normalization. Preserve RGB order and the full byte range.
    std::copy(rgb.begin(), rgb.end(), image_buffer);
    std::copy(state.begin(), state.end(), state_buffer);
    std::fill(state_buffer + state.size(), state_buffer + state_values, 0.f);
}

inline StageC::Actions unpack(const float *source) {
    StageC::Actions result;
    for (auto &row : result) {
        for (auto &x : row) {
            x = *source++;
            if (!std::isfinite(x))
                throw std::runtime_error("Non-finite Stage C action");
        }
    }
    return result;
}
} // namespace stage_c_trt
