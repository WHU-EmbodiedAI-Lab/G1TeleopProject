// Native Stage C inference from a trusted, target-specific TensorRT plan.
#include "trt_contract.hpp"
#include <NvInferRuntime.h>
#include <NvInferVersion.h>
#include <cuda_runtime_api.h>
#include <cstdio>
#include <fcntl.h>
#include <limits>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#if NV_TENSORRT_MAJOR < 8 || (NV_TENSORRT_MAJOR == 8 && NV_TENSORRT_MINOR < 5)
#error "Stage C requires TensorRT 8.5 or newer for named I/O and enqueueV3"
#endif

namespace {
namespace trt = nvinfer1;
namespace contract = stage_c_trt;

class Logger final : public trt::ILogger {
  public:
    void log(Severity severity, const char *message) noexcept override {
        if (severity <= Severity::kERROR && message)
            std::fprintf(stderr, "TensorRT: %s\n", message);
    }
};
Logger logger;

void cuda_check(cudaError_t code, const char *operation) {
    if (code != cudaSuccess)
        throw std::runtime_error(std::string(operation) + ": " + cudaGetErrorString(code));
}

std::unique_ptr<trt::ICudaEngine> load_engine(trt::IRuntime &runtime, const std::string &path) {
    // Map the file only for synchronous deserialization. Avoid a second full-size host buffer on Jetson.
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
        throw std::runtime_error("Cannot open the TensorRT plan");
    struct stat info{};
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_size <= 0 ||
        static_cast<std::uintmax_t>(info.st_size) > std::numeric_limits<std::size_t>::max()) {
        close(fd);
        throw std::runtime_error("Expected a nonempty regular TensorRT plan file");
    }
    const auto bytes = static_cast<std::size_t>(info.st_size);
    auto *view = mmap(nullptr, bytes, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (view == MAP_FAILED)
        throw std::runtime_error("Unable to map TensorRT plan");
    // deserializeCudaEngine is noexcept and completes its reads before it returns.
    std::unique_ptr<trt::ICudaEngine> engine(runtime.deserializeCudaEngine(view, bytes));
    munmap(view, bytes);
    if (!engine)
        throw std::runtime_error("TensorRT could not deserialize this plan on the current device");
    return engine;
}

contract::Dimensions dimensions(const trt::Dims &dims) {
    if (dims.nbDims != 3 && dims.nbDims != 4)
        throw std::runtime_error("Invalid Stage C tensor rank");
    return contract::Dimensions(dims.d, dims.d + dims.nbDims);
}

void validate_io(const trt::ICudaEngine &engine, const trt::IExecutionContext &context) {
    if (engine.getNbIOTensors() != 3 || engine.getNbOptimizationProfiles() != 1)
        throw std::runtime_error("Expected one fixed TensorRT profile with three I/O tensors");
#if NV_TENSORRT_MAJOR < 10
    if (engine.hasImplicitBatchDimension())
        throw std::runtime_error("Stage C requires explicit batch dimensions");
#endif
    std::vector<contract::Tensor> tensors;
    for (int i = 0; i < 3; ++i) {
        const char *name = engine.getIOTensorName(i);
        if (!name)
            throw std::runtime_error("Unnamed TensorRT I/O");
        const auto mode = engine.getTensorIOMode(name);
        if (mode != trt::TensorIOMode::kINPUT && mode != trt::TensorIOMode::kOUTPUT)
            throw std::runtime_error("Invalid TensorRT I/O direction");
        const auto shape = dimensions(engine.getTensorShape(name));
        if (shape != dimensions(context.getTensorShape(name)))
            throw std::runtime_error("Stage C context and engine shapes disagree");
        tensors.push_back(
            {name, mode == trt::TensorIOMode::kINPUT, shape, dimensions(context.getTensorStrides(name)),
             engine.getTensorDataType(name) == trt::DataType::kFLOAT,
             engine.getTensorLocation(name) == trt::TensorLocation::kDEVICE,
             engine.getTensorFormat(name) == trt::TensorFormat::kLINEAR, engine.isShapeInferenceIO(name),
             engine.getTensorVectorizedDim(name), engine.getTensorComponentsPerElement(name),
             engine.getTensorBytesPerComponent(name)});
    }
    contract::validate(tensors);
}

struct Stream {
    cudaStream_t value{};
    Stream() { cuda_check(cudaStreamCreateWithFlags(&value, cudaStreamNonBlocking), "create CUDA stream"); }
    Stream(const Stream &) = delete;
    Stream &operator=(const Stream &) = delete;
    ~Stream() {
        cudaStreamSynchronize(value);
        cudaStreamDestroy(value);
    }
};

struct Buffer {
    struct HostDelete {
        void operator()(float *p) const noexcept { cudaFreeHost(p); }
    };
    struct DeviceDelete {
        void operator()(float *p) const noexcept { cudaFree(p); }
    };
    std::unique_ptr<float, HostDelete> host;
    std::unique_ptr<float, DeviceDelete> device;
    const std::size_t bytes;
    explicit Buffer(std::size_t count) : bytes(count * sizeof(float)) {
        void *ptr = nullptr;
        cuda_check(cudaMallocHost(&ptr, bytes), "allocate pinned Stage C buffer");
        host.reset(static_cast<float *>(ptr));
        cuda_check(cudaMalloc(&ptr, bytes), "allocate Stage C device buffer");
        device.reset(static_cast<float *>(ptr));
    }
    void upload(cudaStream_t stream) const {
        cuda_check(cudaMemcpyAsync(device.get(), host.get(), bytes, cudaMemcpyHostToDevice, stream),
                   "upload Stage C input");
    }
};
} // namespace

struct StageC::Impl {
    // Lifetime order: drain the stream before destroying the context and buffers, then the engine and
    // runtime.
    std::unique_ptr<trt::IRuntime> runtime;
    std::unique_ptr<trt::ICudaEngine> engine;
    Buffer image{contract::image_values}, state{contract::state_values}, actions{contract::action_values};
    std::unique_ptr<trt::IExecutionContext> context;
    Stream stream;
    std::mutex mutex;
    bool failed = false;
    explicit Impl(const std::string &path) {
        runtime.reset(trt::createInferRuntime(logger));
        if (!runtime)
            throw std::runtime_error("Unable to create TensorRT runtime");
        engine = load_engine(*runtime, path);
        context.reset(engine->createExecutionContext());
        if (!context)
            throw std::runtime_error("Unable to create TensorRT execution context");
        validate_io(*engine, *context);
        if (!context->setTensorAddress("image", image.device.get()) ||
            !context->setTensorAddress("state", state.device.get()) ||
            !context->setTensorAddress("actions", actions.device.get()))
            throw std::runtime_error("Cannot bind Stage C CUDA buffers");
    }
    Actions infer(const std::vector<unsigned char> &rgb, const State &normalized) {
        std::lock_guard<std::mutex> guard(mutex);
        if (failed)
            throw std::runtime_error("Cannot reuse a failed TensorRT execution context");
        contract::prepare(rgb, normalized, image.host.get(), state.host.get());
        try {
            image.upload(stream.value);
            state.upload(stream.value);
            // An unwritten output must fail finite-value checks, even after a successful previous run.
            cuda_check(cudaMemsetAsync(actions.device.get(), 0xff, actions.bytes, stream.value),
                       "clear Stage C output");
            if (!context->enqueueV3(stream.value))
                throw std::runtime_error("Stage C enqueueV3 failed");
            cuda_check(cudaMemcpyAsync(actions.host.get(), actions.device.get(), actions.bytes,
                                       cudaMemcpyDeviceToHost, stream.value),
                       "download Stage C output");
            cuda_check(cudaStreamSynchronize(stream.value), "synchronize Stage C inference");
            return contract::unpack(actions.host.get());
        } catch (...) {
            failed = true;
            cudaStreamSynchronize(stream.value);
            throw;
        }
    }
};
StageC::StageC(const std::string &path, const std::string &device) {
    if (device != "cuda")
        throw std::invalid_argument("The TensorRT backend requires device=cuda");
    impl_ = std::make_unique<Impl>(path);
}
StageC::~StageC() = default;
StageC::Actions StageC::infer(std::vector<unsigned char> &rgb, const State &normalized) {
    return impl_->infer(rgb, normalized);
}
