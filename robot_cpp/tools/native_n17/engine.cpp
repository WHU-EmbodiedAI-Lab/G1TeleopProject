#include "engine.hpp"
#include <torch/script.h>
#include <torch/csrc/jit/runtime/graph_executor.h>
#include <ATen/Parallel.h>

struct StageC::Impl {
    std::unique_ptr<torch::jit::GraphOptimizerEnabledGuard> optimizer;
    torch::jit::Module module;
    Impl(const std::string &path, const std::string &device) : module(torch::jit::load(path)) {
        // Preserve CPU scalar constants. Mapping every tensor to MPS would
        // convert double-valued trace constants to an unsupported device type.
        if (device != "mps" && device != "cuda")
            throw std::runtime_error("Unsupported model device");
        // Cross-exported Jetson modules store their buffers on CPU. Move
        // registered buffers only, leaving scalar constants on the host.
        if (device == "cuda") {
            // This fixed-shape graph needs no online specialization. The
            // profiling executor otherwise spends ~23 s on its second pass.
            optimizer = std::make_unique<torch::jit::GraphOptimizerEnabledGuard>(false);
            module.to(torch::Device(torch::kCUDA, 0));
        }
        module.eval();
    }
};
StageC::StageC(const std::string &path, const std::string &device) {
    at::set_num_threads(3);
    impl_ = std::make_unique<Impl>(path, device);
}
StageC::~StageC() = default;
StageC::Actions StageC::infer(std::vector<unsigned char> &rgb, const State &normalized) {
    torch::NoGradGuard no_grad;
    if (rgb.size() != 256 * 256 * 3)
        throw std::runtime_error("Expected 256 RGB");
    auto image = torch::from_blob(rgb.data(), {1, 256, 256, 3}, torch::kUInt8);
    auto state = torch::zeros({1, 1, 132}, torch::kFloat32);
    std::copy(normalized.begin(), normalized.end(), state.data_ptr<float>());
    auto result = impl_->module.forward({image, state}).toTensor().cpu().contiguous();
    if (result.dim() != 3 || result.size(0) != 1 || result.size(1) != 40 || result.size(2) != 26 ||
        result.scalar_type() != torch::kFloat32 || !result.isfinite().all().item<bool>())
        throw std::runtime_error("Invalid Stage C output");
    Actions actions;
    for (int i = 0; i < 40; ++i)
        std::copy_n(result.data_ptr<float>() + i * 26, 26, actions[i].begin());
    return actions;
}
