// The same layout validation and CPU conversions as the TensorRT client.
// No engine, CUDA headers, weights, images, sockets or robot hardware are required.
#include "../tools/native_n17/trt_contract.hpp"
#include <iostream>
#include <limits>

namespace {
using namespace stage_c_trt;
void require(bool value) {
    if (!value)
        throw std::runtime_error("TensorRT contract check failed");
}
template <typename F> void reject(F test) {
    try {
        test();
    } catch (const std::runtime_error &) {
        return;
    } catch (const std::invalid_argument &) {
        return;
    }
    throw std::runtime_error("Invalid Stage C I/O was accepted");
}
void layouts() {
    const std::vector<Tensor> valid = {
        {"state", true, {1, 1, 132}, {132, 132, 1}, true, true, true, false, -1, 1, 4},
        {"actions", false, {1, 40, 26}, {1040, 26, 1}, true, true, true, false, -1, 1, 4},
        {"image", true, {1, 256, 256, 3}, {196608, 768, 3, 1}, true, true, true, false, -1, 1, 4}};
    validate(valid); // Named I/O must be insensitive to enumeration order.
    auto reject_layout = [&](auto edit) {
        auto tensors = valid;
        edit(tensors);
        reject([&] { validate(tensors); });
    };
    reject_layout([](auto &io) { io.pop_back(); });
    reject_layout([](auto &io) { io.push_back(io.front()); });
    reject_layout([](auto &io) { io[0] = io[1]; });
    reject_layout([](auto &io) { io[0].name = "xyz"; });
    reject_layout([](auto &io) { io[1].input = true; });
    reject_layout([](auto &io) { io[0].shape[2] = -1; });
    reject_layout([](auto &io) { io[0].shape[2] = 26; });
    reject_layout([](auto &io) { io[1].shape[1] = 16; });
    reject_layout([](auto &io) { io[2].shape = {1, 3, 256, 256}; });
    reject_layout([](auto &io) { io[2].strides[1] = 1024; });
    reject_layout([](auto &io) { io[1].strides.pop_back(); });
    reject_layout([](auto &io) { io[1].on_device = false; });
    reject_layout([](auto &io) { io[0].fp32 = false; });
    reject_layout([](auto &io) { io[2].linear = false; });
    reject_layout([](auto &io) { io[0].shape_io = true; });
    reject_layout([](auto &io) { io[1].vectorized_axis = 0; });
    reject_layout([](auto &io) { io[1].components = 4; });
    reject_layout([](auto &io) { io[1].component_bytes = 2; });
}
void values() {
    std::vector<unsigned char> rgb(image_values);
    for (std::size_t i = 0; i < rgb.size(); ++i)
        rgb[i] = static_cast<unsigned char>(i);
    StageC::State state{};
    state[0] = -1;
    state[25] = 1;
    std::vector<float> image(image_values, -1.f);
    std::array<float, state_values> padded;
    padded.fill(23.f);
    auto pack = [&] { prepare(rgb, state, image.data(), padded.data()); };
    pack();
    for (std::size_t i = 0; i < rgb.size(); ++i)
        require(image[i] == rgb[i]);
    for (std::size_t i = 0; i < padded.size(); ++i)
        require(padded[i] == (i < 26 ? state[i] : 0.f));
    state[1] = std::numeric_limits<float>::quiet_NaN();
    reject(pack);
    state[1] = 1.1f;
    reject(pack);
    state[1] = 0.f;
    rgb.pop_back();
    reject(pack);
    std::array<float, action_values> actions{};
    for (std::size_t i = 0; i < actions.size(); ++i)
        actions[i] = static_cast<float>(i);
    auto result = unpack(actions.data());
    for (std::size_t i = 0; i < result.size(); ++i)
        for (std::size_t j = 0; j < result[i].size(); ++j)
            require(result[i][j] == actions[26 * i + j]);
    actions.back() = std::numeric_limits<float>::quiet_NaN(); // Padding is checked as well.
    reject([&] { unpack(actions.data()); });
    actions.back() = 0;
    actions[0] = std::numeric_limits<float>::infinity();
    reject([&] { unpack(actions.data()); });
}
} // namespace
int main() {
    layouts();
    values();
    std::cout << "Stage C TensorRT CPU contract checks passed\n";
}
