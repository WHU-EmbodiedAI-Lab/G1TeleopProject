#include "engine.hpp"
#include <torch/script.h>
#include <torch/csrc/jit/ir/constants.h>
#include <torch/csrc/jit/runtime/graph_executor.h>
#include <ATen/Parallel.h>
#include <algorithm>
#include <fstream>

namespace {
// Qwen3-VL uses the user header followed by consecutive
// <vision_start> grid <vision_end> blocks and the instruction.
constexpr int64_t dim = 2048, vocab = 151936, imageStart = 4, wireEnd = 68, pad = 151655;
using IDs = std::vector<int64_t>;

void check_layout(bool ok) {
    if (!ok)
        throw std::runtime_error("instruction_incompatible");
}

// Inspect the actual exported model, independent of the path and manifest.
// Do not infer the number of cameras from the length of a user instruction.
struct Layout {
    static constexpr int64_t rows = 8;
    int64_t length, views, cols;
    int64_t cells() const { return rows * cols; }
    int64_t stride() const { return cells() + 2; }
    int64_t prefix() const { return imageStart - 1 + views * stride(); }
    at::Tensor image_mask(int64_t size) const {
        auto mask = at::zeros({size}, at::kBool);
        for (int64_t i = 0; i < views; ++i) {
            const auto start = imageStart + i * stride();
            mask.slice(0, start, start + cells()).fill_(true);
        }
        return mask;
    }
    explicit Layout(const torch::jit::Module &module) {
        const auto slot = module.type()->findAttributeSlot("tensor_496");
        check_layout(slot && module.type()->is_buffer(*slot));
        const auto mask = module.attr("tensor_496").toTensor().cpu();
        check_layout(mask.dim() == 1 && mask.scalar_type() == at::kBool);
        length = mask.size(0);
        const auto count = mask.sum().item<int64_t>();
        check_layout(count == 64 || count == 3 * 112);
        views = count == 64 ? 1 : 3;
        cols = count / (views * rows);
        const int64_t text = length - prefix() - 2;
        check_layout(text >= 1 && text <= 128 && mask.equal(image_mask(length)));
    }
};

// The wire format is always the existing single-image template, including
// when the same saved task is switched between single- and multi-view models.
IDs expand_prompt(const IDs &ids, const Layout &layout) {
    constexpr int64_t prefix[] = {151644, 872, 198, 151652};
    if (ids.size() < 72 || ids.size() > 71 + 128 ||
        !std::equal(std::begin(prefix), std::end(prefix), ids.begin()) ||
        !std::all_of(ids.begin() + imageStart, ids.begin() + wireEnd, [](auto x) { return x == pad; }) ||
        ids[wireEnd] != 151653 || ids[ids.size() - 2] != 151645 || ids.back() != 198 ||
        !std::all_of(ids.begin() + wireEnd + 1, ids.end() - 2, [](auto x) { return x >= 0 && x < 151643; }))
        throw std::runtime_error("invalid_instruction");
    IDs expanded(ids.begin(), ids.begin() + imageStart - 1);
    for (int64_t i = 0; i < layout.views; ++i) {
        expanded.push_back(151652);
        expanded.insert(expanded.end(), layout.cells(), pad);
        expanded.push_back(151653);
    }
    expanded.insert(expanded.end(), ids.begin() + wireEnd + 1, ids.end());
    return expanded;
}

// Only read the rows used by this prompt, never upload the vocabulary to
// the GPU. Both deployment targets store BF16 in little-endian byte order.
at::Tensor embeddings(const std::string &path, const IDs &ids) {
    constexpr std::streamoff bytes = dim * 2;
    std::ifstream table(path, std::ios::binary | std::ios::ate);
    if (!table || table.tellg() != vocab * bytes)
        throw std::runtime_error("instruction_table_unavailable");
    auto packed = at::zeros({int64_t(ids.size()), dim}, at::kBFloat16);
    auto *data = static_cast<char *>(packed.data_ptr());
    for (size_t i = 0; i < ids.size(); ++i) {
        if (ids[i] == pad)
            continue;
        if (!table.seekg(ids[i] * bytes).read(data + i * bytes, bytes))
            throw std::runtime_error("instruction_table_unavailable");
    }
    auto result = packed.to(at::kFloat);
    if (!result.isfinite().all().item<bool>())
        throw std::runtime_error("instruction_table_unavailable");
    return result;
}

// Each grid advances the text axis by its largest spatial extent. On the
// three-camera model token offsets 4, 118 and 232 become positions 4, 20, 36.
at::Tensor rotary_angles(int64_t length, const Layout &layout) {
    auto positions = at::empty({length, 64}, at::kFloat);
    auto p = positions.accessor<float, 2>();
    int64_t shift = 0;
    for (int64_t i = 0; i < length; ++i) {
        const int64_t cell = (i - imageStart) % layout.stride();
        const bool visual = cell >= 0 && cell < layout.cells() && i < layout.prefix();
        const int64_t axes[] = {0, cell / layout.cols, cell % layout.cols};
        for (int64_t j = 0; j < 64; ++j) {
            if (visual)
                p[i][j] = float(i - shift - cell + axes[j < 60 ? j % 3 : 0]);
            else
                p[i][j] = float(i - shift);
        }
        if (visual && cell + 1 == layout.cells())
            shift += layout.cells() - std::max(layout.rows, layout.cols);
    }
    auto inv = at::pow(5000000., at::arange(64, at::kFloat) / 64).reciprocal();
    return (positions * inv).repeat({1, 2});
}

IDs reshape_size(torch::jit::Value *value) {
    if (auto v = torch::jit::toIValue(value); v && v->isIntList())
        return v->toIntVector();
    IDs shape;
    if (value->node()->kind() == c10::prim::ListConstruct) {
        for (auto *part : value->node()->inputs()) {
            auto v = torch::jit::toIValue(part);
            if (!v || !v->isInt())
                return {};
            shape.push_back(v->toInt());
        }
    }
    return shape;
}

// Tracing fixed the original language length in Q/K/V and attention output
// reshapes. Work on the in-memory graph before its first execution, creating
// fresh shape lists so that unrelated uses of scalar constants cannot change.
void specialize_length(torch::jit::Module &module, const Layout &layout, int64_t length) {
    const auto originalLength = layout.length;
    auto method = module.get_method("forward");
    auto graph = method.graph();
    const IDs qkv{1, originalLength, -1, 128}, output{1, originalLength, dim};
    std::vector<torch::jit::Node *> nodes;
    std::array<size_t, 5> uses{};
    size_t causal_layers = 0;
    for (auto *node : graph->nodes()) {
        if (node->kind() == c10::prim::GetAttr) {
            const auto &name = node->s(c10::attr::name);
            for (size_t i = 0; i < uses.size(); ++i)
                if (name == "tensor_" + std::to_string(495 + i))
                    uses[i] += node->output()->uses().size();
        } else if (node->kind() == c10::Symbol::fromQualString("aten::scaled_dot_product_attention") &&
                   node->inputs().size() >= 6) {
            // The fused variant applies the triangular mask inside SDPA.
            auto causal = torch::jit::toIValue(node->input(5));
            if (causal && causal->isBool() && causal->toBool())
                ++causal_layers;
        } else if (node->kind() == c10::aten::reshape) {
            auto shape = reshape_size(node->input(1));
            if (shape == qkv || shape == output) {
                check_layout(shape == (nodes.size() % 4 == 3 ? output : qkv));
                nodes.push_back(node);
            }
        }
    }
    const bool explicit_mask = uses == std::array<size_t, 5>{1, 1, 16, 32, 32} && !causal_layers;
    // The packed rotary variant shares one signed sine table among layers.
    const bool fused_mask = layout.views == 3 && causal_layers == 16 &&
                            (uses == std::array<size_t, 5>{1, 1, 0, 32, 32} ||
                             uses == std::array<size_t, 5>{1, 1, 0, 32, 1});
    check_layout(nodes.size() == 16 * 4 && (explicit_mask || fused_mask));
    if (length == originalLength)
        return;
    for (size_t i = 0; i < nodes.size(); ++i) {
        auto shape = i % 4 == 3 ? output : qkv;
        shape[1] = length;
        torch::jit::WithInsertPoint before(nodes[i]);
        nodes[i]->replaceInput(1, graph->insertConstant(shape));
    }
    graph->lint();
    torch::jit::toGraphFunction(method.function()).clear_optimized_graphs();
}
} // namespace

struct StageC::Impl {
    std::unique_ptr<torch::jit::GraphOptimizerEnabledGuard> optimizer;
    torch::jit::Module module;
    const Layout layout;
    bool prompt_locked = false;
    Impl(const std::string &path, const std::string &device) : module(torch::jit::load(path)), layout(module) {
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
void StageC::set_prompt(const std::string &table, const std::vector<int64_t> &wire_ids) {
    torch::NoGradGuard no_grad;
    check_layout(!impl_->prompt_locked);
    const auto &layout = impl_->layout;
    const auto ids = expand_prompt(wire_ids, layout);
    const int64_t originalLength = layout.length;
    auto &module = impl_->module;
    const int64_t length = int64_t(ids.size());
    auto buffer = [&](const char *name, at::IntArrayRef shape, at::ScalarType type) {
        auto slot = module.type()->findAttributeSlot(name);
        check_layout(slot && module.type()->is_buffer(*slot));
        auto value = module.attr(name).toTensor();
        check_layout(value.sizes() == shape && value.scalar_type() == type);
        return value;
    };
    auto old = buffer("tensor_495", {originalLength, dim}, at::kFloat).cpu();
    auto device = module.attr("tensor_495").toTensor().device();
    buffer("tensor_496", {originalLength}, at::kBool);
    buffer("tensor_497", {originalLength, originalLength}, at::kBool);
    buffer("tensor_498", {originalLength, 128}, at::kFloat);
    buffer("tensor_499", {originalLength, 128}, at::kFloat);
    auto inputs = embeddings(table, ids);
    // Check the invariant template embeddings as well as the file size so a
    // different vocabulary cannot silently condition this model.
    const int64_t prefix = layout.prefix();
    check_layout(inputs.slice(0, 0, prefix).equal(old.slice(0, 0, prefix)) &&
                 inputs.slice(0, length - 2).equal(old.slice(0, originalLength - 2)));
    auto image = layout.image_mask(length);
    auto causal = at::ones({length, length}, at::kBool).triu(1);
    auto angles = rotary_angles(length, layout);
    specialize_length(module, layout, length);
    module.setattr("tensor_495", inputs.to(device));
    module.setattr("tensor_496", image.to(device));
    module.setattr("tensor_497", causal.to(device));
    module.setattr("tensor_498", angles.cos().to(device));
    module.setattr("tensor_499", angles.sin().to(device));
    impl_->prompt_locked = true;
}

StageC::Actions StageC::infer(std::vector<unsigned char> &rgb, const State &normalized) {
    torch::NoGradGuard no_grad;
    impl_->prompt_locked = true;
    // Each merged token corresponds to a 32x32 block of RGB pixels.
    const auto &layout = impl_->layout;
    const int64_t height = layout.rows * 32, width = layout.cols * 32;
    if (rgb.size() != static_cast<size_t>(layout.views * height * width * 3))
        throw std::runtime_error("model_incompatible");
    auto image = torch::from_blob(rgb.data(), {layout.views, height, width, 3}, torch::kUInt8);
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
