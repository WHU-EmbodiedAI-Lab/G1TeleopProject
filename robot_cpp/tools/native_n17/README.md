# GR00T N1.7 Stage C 原生推理

`g1_stage_c` 是与控制服务隔离的 C++17 程序，可运行在 PC2 或笔记本。它按模型清单处理前向图像或[头部和双腕三路图像](#checkpoint-12000)、语言指令和 26 维上肢状态。推理进程不需要 Python。权重准备、ONNX 或 TorchScript 导出及离线差分仍需[原实验环境](../../docs/N17.md#模型来源和输入)。

| 场景 | 构建选项 | 模型目录必需文件 |
| --- | --- | --- |
| 机器人本地或带 NVIDIA GPU 的笔记本 | `G1_WITH_TENSORRT=ON` | `manifest.json`、目标主机生成的 `stage_c.plan` |
| Mac MPS 或 CUDA LibTorch | 默认构建 `tools/native_n17` | `manifest.json`、对应后端的 `stage_c.pt` |
| PC2 三相机 checkpoint-12000 | LibTorch CUDA | 每侧各有 `manifest.json`、`stage_c.pt`、`n17_stats.json` |

每个构建只包含一种推理后端。模型文件须来自可信来源，保留在仓库外。下列命令在 `robot_cpp/` 运行。`LAB` 是包含 `G1Cola`、`gr00t-n17-mac` 的私有实验根目录。输出目录须为新目录。三相机模型一次导出左右两个任务，单图模型按侧导出。

![原生推理流程](../../docs/images/inference.svg)

## checkpoint-12000

这版模型在 PC2 用 LibTorch CUDA 运行。按头部广角、左手腕、右手腕的顺序输入三张图，模型控制双臂 14 个关节和双手 12 路电机。**训练数据使用固定骨盆**。移动模式下，原厂步态负责平衡，PC2 保持腰部三轴，平移和转向由操作员控制。先停稳再发抓取指令，装载成功和只读推理结果都不能证明实机抓取效果。

### 导出三相机模型

在 Mac 的 PyTorch 2.5.1 实验环境中，将 `CHECKPOINT` 指向包含权重、配置、处理器和训练统计的原始目录。使用独立输出目录，保留其他模型。

```sh
PY="$LAB/gr00t-n17-mac/simulation/.venv/bin/python"
BASE="$HOME/.local/share/g1-stage-c"
MODEL="$BASE/checkpoint-12000"
"$PY" -B tools/native_n17/jetson_multiview.py \
  --checkpoint "$CHECKPOINT" --lab-root "$LAB" --out "$MODEL"
"$PY" -B tools/native_n17/export_language.py \
  --checkpoint "$CHECKPOINT" \
  --tokenizer "$LAB/gr00t-n17-mac/simulation/tokenizer/tokenizer.json" \
  --manifest "$MODEL/right/manifest.json"
```

`left/` 和 `right/` 通过硬链接共享一份 `stage_c.pt`。导出图内置右手指令，左手清单提供 `default_instruction_b64`。用户在 G1Controller 中填写的指令优先。两份清单的 `num_images` 均为 3，两个目录的 `n17_stats.json` 应完全相同。

### 安装到 PC2

1. 首次安装先按 [PC2 LibTorch CUDA](#pc2-libtorch-cuda) 准备运行环境。已有 `jetson-current` 时，在停止推理后从 Mac 运行 `tools/native_n17/deploy_instructions.sh "$PC2_HOST" "$MODEL/right/manifest.json"`，更新机载执行器、入口和匹配的语言词向量表。这个脚本不部署模型和控制服务。
2. 将整个 `checkpoint-12000` 目录传到 PC2 的 `~/.local/share/g1-stage-c/`，保留硬链接以节省空间，逐文件核对 SHA-256。校验 Mac 的 `language/tokenizer.json` 和 PC2 的 `language/<语言指纹>.bf16` 与清单匹配。
3. 在 PC2 的 `jetson-current/camera/` 放入该机的 `front-1920x1080.json`、`left-1920x1080.json`、`right-1920x1080.json` 和 `handeye-extrinsics.json`。核实三台设备与标定编号一一对应。
4. 更新机载控制服务。将任一侧导出的 `n17_stats.json` 复制到服务配置项 `n17_stats` 所指文件的**同一目录**，命名为 `checkpoint-12000-stats.json`。保留原单图统计文件。检查 `n17_enabled=true` 和 `calibrated_hand_ranges` 中全部 12 路手部标定。服务启动时读取统计文件，在停止任务、确认机身和四肢有独立支撑后切换服务。执行还需机载服务允许 `n17_targets`。

### 核对真机输入和任务

在 PC2 上使用只读模式。以下命令不发送关节目标或移动指令。

```sh
BASE="$HOME/.local/share/g1-stage-c"
cd "$BASE/jetson-current"
./bin/g1_stage_c --check-rig camera
./run shadow right 5 "$BASE/checkpoint-12000/right"
./run shadow left 5 "$BASE/checkpoint-12000/left"
```

客户端按清单选择 `GET /v2/n17/observation12000`。服务取三路原始 1920×1080 JPEG，各帧时间差及各帧与同一关节采样的时间差都须小于 50 毫秒。界面预览帧率和画质不影响模型输入。执行器核对三帧摘要与组合摘要，按各自标定生成 640×360 画面，再处理成每路 448×256 RGB。核对 `camera_spread_ms`、`model_ms`、`age_ms` 和 `executed=false`。出现 `camera_not_synchronized` 时检查三路采集时序，出现 `checkpoint_12000_unavailable` 时检查服务读取的统计文件路径。

在 G1Controller 的「VLA 任务」中选择「机器人 PC2」，设置与任务侧一致的 `~/.local/share/g1-stage-c/checkpoint-12000/left` 或 `~/.local/share/g1-stage-c/checkpoint-12000/right`。路径需保留 `checkpoint-12000`，面板据此显示摆位按钮并选择三相机授权。若 Mac 已有本次部署的 `checkpoint-12000/pc2-installed.sha256` 回执，控制台首次识别时会导入两个任务。按[移动模式操作说明](../../../G1Controller/docs/ManualControl.md#一边手动移动一边让-vla-控制上肢)预热并发指令。

## 自定义指令与语言资源

G1Controller 1.8.1 起可以直接编辑任务中的「模型指令」。当前版本支持 `export.py` 导出的 16 层、2048 维 Qwen3-VL 单图模型、对应的 LibTorch CUDA 转换版本和上面的三相机导出。TensorRT 引擎仍只支持导出时的指令。

在 Mac 上从对应原始检查点提取语言词向量表。工具会校验分词器摘要、语言权重指纹和嵌入表尺寸。目录 `~/.local/share/g1-stage-c/language/` 下只需一份 `tokenizer.json` 和每组语言权重各一份 `<语言指纹>.bf16`。左右手共用同一语言主干时无需重复导出。模型文件与语言资源应保留在私有目录中。

```sh
BASE="$HOME/.local/share/g1-stage-c"
PY="$LAB/gr00t-n17-mac/simulation/.venv/bin/python"
"$PY" tools/native_n17/export_language.py \
  --checkpoint "$LAB/gr00t-n17-mac/g1-revo2/policy/checkpoint" \
  --tokenizer "$LAB/gr00t-n17-mac/simulation/tokenizer/tokenizer.json" \
  --manifest "$BASE/mps-right/manifest.json"
```

更新 Mac 的 `~/.local/share/g1-stage-c-mac/bin/g1_stage_c`。对于已有 `jetson-current` LibTorch 部署的 PC2，停止 VLA 后可在 Mac 上运行 `tools/native_n17/deploy_instructions.sh "$PC2_HOST"`。它通过已认证的 SSH 传输词向量表和 C++ 源码，在 PC2 编译并备份旧执行器，再切换入口。不会重启控制服务或发出运动指令。需要指定其他语言权重时，第二个参数传入对应导出目录的 `manifest.json`。

控制台按单图模板编码用户文本，保留 64 个视觉词元。三相机执行器将模板展开为每路 112 个视觉词元。执行器根据清单中的 `model.language` 选择词向量表，核对模板与张量布局，在内存中按任务长度调整语言层。预热完成后通过 `instruction_active` 和 `prompt` 确认实际指令。只有收到匹配的发送请求才会向控制服务提交目标。

## PC2 LibTorch CUDA

当前控制台使用独立的 `jetson-current/run`。机载实测为 Orin NX、L4T R35.3.1、CUDA 11.4 与 [NVIDIA Jetson PyTorch 2.1.0a0+41361538.nv23.06](https://forums.developer.nvidia.com/t/pytorch-for-jetson/72048/1348)。解包官方 wheel 到私有版本目录，使用其中的 C++ 库。Python 3.8 只负责校验参数、持有单实例锁并通过 `exec` 交接给 C++，无需向系统 Python 或 conda 安装 torch。平时没有常驻的推理进程。

在 Mac 使用原始导出环境 PyTorch 2.5.1，以下仅对该版本、指定 Stage C 图验证过。参考清单中的合成动作来自 CPU FP32。旧目录名中的 trt 仅表示参考清单所在位置，导出与推理不加载引擎。使用新的私有目录，不覆盖运行中的版本。

```sh
PY="$LAB/gr00t-n17-mac/simulation/.venv/bin/python"
BASE="$HOME/.local/share/g1-stage-c"
for side in left right; do
  "$PY" -B tools/native_n17/jetson_export.py --source "$BASE/mps-$side" \
    --reference "$BASE/trt-$side/manifest.json" --out "$BASE/jetson-$side"
done
```

导出器把固定设备改成 CUDA，将 1,057 处线性运算的输入、权重和偏置转为 FP16，线性运算后转回 FP32。残差、归一化和注意力保留 FP32。两侧各约 4.72 GiB。当前 CUDA 执行器关闭在线图优化，避免第二轮约 23 秒的特化开销。这个选择增加了约 50 ms 的稳态耗时，缩短了首次启动，避免在首次真实观测上继续编译。

在 PC2 新私有目录 `$R` 下，将本项目的 `tools/native_n17`、`config/n17_stats.json`、`vendor/nlohmann`、`src/n17.cpp` 和 `include/g1` 按原相对路径放在 `$R/src` 中。将对应设备的内外参放入 `$R/camera`，两侧模型目录放入 `$R/left`、`$R/right`。先校验所有文件 SHA-256，核对统计文件与服务一致。机载测试命令如下。

```sh
cd "$R"
unzip "$WHEEL" 'torch/lib/*' 'torch/include/*' 'torch/share/*' 'torch/version.py'
cmake -S src/tools/native_n17 -B build -DCMAKE_BUILD_TYPE=Release \
  -DTORCH_ROOT="$PWD/torch" -DG1_WITH_TENSORRT=OFF -DCMAKE_INSTALL_PREFIX="$PWD"
cmake --build build -j2 && cmake --install build
install -m 700 src/tools/native_n17/jetson_run.py run
bin/g1_stage_c --check-camera camera
ldd bin/g1_stage_c | grep -E 'torch_cuda|not found'
for side in left right; do
  ./run benchmark "$side" 8
  ./run shadow "$side" 5
done
```

确认显式加载了 `libtorch_cuda.so`，基准误差与机载日志符合预期，标定编号一致，诊断回执均为 `executed=false`。空闲时将 `~/.local/share/g1-stage-c/jetson-current` 指向已验证的版本目录。版本目录保留原路径，便于回退。G1Controller 1.8.0 及以上使用 `run prepare <side> <epoch> <runtime_id> <模型目录>`。请同时更新 Mac 和 PC2 上的 `g1_stage_c` 以及 PC2 入口 `run`。预热后执行器输出 `mode=ready`，等待同一会话的「发指令」。停止、断开 SSH 或在发送前关闭标准输入都会终止等待。旧版命令行 `--execute` 仍会直接执行，控制台不会回退到该模式。机载服务独立仲裁目标。请先核对支撑、净空、持位和首步偏差。

## TensorRT

### 1. 在开发机导出并核对

在原实验依赖之外，本次使用 PyTorch 2.5.1、onnx 1.17.0、onnxruntime 1.20.1 和 protobuf 5.29.5。导出用 CPU，不需要 NVIDIA 显卡。差分另需本机两组可乐存档。导出器只使用合成图像与状态，不打包真实图像和关节记录。

```sh
PY="$LAB/gr00t-n17-mac/simulation/.venv/bin/python"
MODEL="$HOME/.local/share/g1-stage-c/trt-right"
"$PY" -B tools/native_n17/export.py --lab-root "$LAB" --out "$MODEL" --format onnx --side right
"$PY" -B tests/onnx_parity.py --lab-root "$LAB" --model "$MODEL"
```

导出生成 `stage_c.onnx`、`stage_c.weights`、`manifest.json`。固定形状、opset 16，外部权重约 9.4 GiB。构建引擎时三份文件保持同目录、同名。权重文件大小不能用于推断运行峰值内存，构建时还需要解析、转换和优化空间。

| 张量名 | 方向和形状 | 内容 |
| --- | --- | --- |
| `image` | 输入，`[1,256,256,3]` | 完成实验预处理的 RGB，FP32 值域 0–255 |
| `state` | 输入，`[1,1,132]` | 前 26 项为归一化状态，其余补零 |
| `actions` | 输出，`[1,40,26]` | 归一化动作，按实验统计解码前 16 步 |

客户端检查单个固定 profile、三个具名线性 FP32 GPU 张量、形状、步长、地址与数值。复用 CUDA 流、锁页主机内存和设备缓冲区，通过 `enqueueV3` 推理。运行失败会终止，不降级为其他模型。

### 2. 在目标 NVIDIA 机器上构建

需要 CMake 3.18+、C++17、OpenSSL、libcurl、libjpeg-turbo、TensorRT 8.5+ 和 CUDA Runtime 开发文件。单独构建此目标不需要 LibTorch 或编译器 nvcc。使用与目标板驱动匹配的 NVIDIA 软件栈，核对实际安装版本。参考 [JetPack 5.1.1 组件版本](https://developer.nvidia.com/embedded/jetpack-sdk-511) 和 [NVIDIA trtexec 使用说明](https://docs.nvidia.com/deeplearning/tensorrt/latest/reference/command-line-programs.html)。

```sh
cmake -S tools/native_n17 -B build-trt -DCMAKE_BUILD_TYPE=Release -DG1_WITH_TENSORRT=ON
cmake --build build-trt --target g1_stage_c -j 2
# MODEL 指向本机三份导出文件所在的私有目录。使用目标环境的 trtexec。
trtexec --onnx="$MODEL/stage_c.onnx" --saveEngine="$MODEL/stage_c.plan"
./build-trt/g1_stage_c --model "$MODEL" --stats config/n17_stats.json --benchmark 20
```

若用主工程开启 `-DG1_WITH_TENSORRT=ON`，程序位于 `build/tools/native_n17/g1_stage_c`。使用同一 GPU、软件栈和实际部署配置生成 plan。不要跨架构复制引擎。先核验基准精度，再考虑目标版本支持的混合精度，保持外部输入输出 FP32，并重新核验误差。不同 TensorRT 版本的参数可能变化，见 [NVIDIA 迁移说明](https://docs.nvidia.com/deeplearning/tensorrt/latest/api/migration/tensorrt-10x-to-11x-trtexec.html)。

`--benchmark N` 不读凭据，不联网。先跑一次，再报告 N 次的 p50、p95 毫秒和 `synthetic_max_abs_error_rad`，后者对照本次导出保存的 CPU 合成参考动作。未提供参考的旧清单返回 null。时间只包括引擎前向及输入输出处理，不包含采集、HTTP、模型加载和引擎创建。合成测试不能证明真实任务精度。

### 3. 已验证范围

- 两组 `live01`、`live02` 右手存档经 CPU ONNX Runtime 对照原输出，每组 416 个绝对角，最大误差分别约 1.307×10⁻⁶ 和 1.434×10⁻⁶ rad。
- 在 Mac 上完成张量约束与异常输入单测，用 TensorRT 8.5.2 / CUDA 11.4 和 10.3 / CUDA 12.6 头文件交叉编译，完整程序链接了 Linux ARM64 的 `libnvinfer.so.8` 和 `libcudart.so.11.0`。
- **此处仅指 TensorRT 路径，未生成可用的机载 plan。** 目标解析器对大文件外部偏移、索引和掩码算子的支持，构建和推理峰值内存、实际吞吐、热降频与动作误差仍需核对。任一步不满足时，保持诊断模式，不能据此启用自动动作。

## LibTorch

使用和目标设备相同后端、匹配版本的 PyTorch 与 LibTorch。以下以 Mac MPS 为例，CUDA 需在对应主机将 `--device` 改为 `cuda`。`CMAKE_PREFIX_PATH` 指向本机 LibTorch 与其他依赖。

```sh
PY="$LAB/gr00t-n17-mac/simulation/.venv/bin/python"
MODEL="$HOME/.local/share/g1-stage-c/mps-right"
"$PY" -B tools/native_n17/export.py --lab-root "$LAB" --out "$MODEL" --side right --device mps
cmake -S tools/native_n17 -B build-native -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="/path/to/libtorch;/path/to/dependencies"
cmake --build build-native --target g1_stage_c
./build-native/g1_stage_c --model "$MODEL" --stats config/n17_stats.json --benchmark 3
```

Mac 回环使用 `live01` 右手样本，416 个动作值与存档一致，仿真写入 0。两张图的预处理与 OpenCV 对照了 393,216 个 RGB 通道值。使用已构建的 `g1_fixture` 可复现下列离线回归。

```sh
"$PY" -B tests/fixture_server.py --build ./build --assets ./assets \
  --lab-root "$LAB" --case live01 --side right \
  --native-client ./build-native/g1_stage_c --model "$MODEL"
```

## 两种后端共用的只读模式

主服务需配置 `n17_enabled=true` 和正确的 `n17_stats`。在已启用目标的真机服务上也可使用 `--allow-live-read-only`。客户端强制核对诊断回执 `shadow_only=true` 与 `executed=false`，从 `GET /v2/n17/observation`（单图）或 `GET /v2/n17/observation12000`（三相机）读取观测，仅向 `POST /v2/n17/prediction` 提交诊断，不发送动作。默认只接受仿真观测。真实设备还需显式 `--allow-live-read-only`。诊断使用单独的 API 令牌。前向相机冷启动约 600 ms 仍无新鲜图像时，服务端返回 `camera_unavailable`，本次请求失败。

```sh
# PC2 本地诊断示例。笔记本使用已验证的 SSH 回环转发端口 18765，并选择本机构建的程序。
./build-trt/g1_stage_c --model "$MODEL" --stats config/n17_stats.json \
  --port 8765 --token-file "$HOME/.config/g1-controller/api.token" \
  --samples 5 --allow-live-read-only
```

`--samples N` 复用同一次加载，逐次请求新观测。检查 `model_ms`、`age_ms`、`stale_sample`、`target_expired`、`first_arm_delta_max_rad` 和 `executed=false`。TensorRT 进程在取样前先预热。详见[观测与授权](../../docs/N17.md)。
