# G1TeleopProject

**WHU Embodied AI Lab · Unitree G1 双臂遥操与示教采集**

操作员用 Apple Vision Pro 驱动 G1 双臂和 BrainCo 灵巧手。机器人上的 PC2 负责运动控制、三路相机采集和数据保存。Mac 和 Windows 控制台可以查看实时反馈、回放示教数据，也可以运行 GR00T N1.7 模型。使用头显独立遥操时，无需打开电脑控制台。

## 控制模式

[四种模式与操作说明](robot_cpp/docs/ASSISTED.md) · [手动与 VLA API](G1Controller/docs/ManualControl.md) · [提交与发布规范](AGENT.md)

「仅上肢」「移动 + 上肢」「全身控制」支持手动、API、Vision Pro 和 VLA 控制上肢。头显只可切入前两种模式，且只有「移动 + 上肢」可开启跟随移动。「全身运动控制」通过原厂步态移动和转向。「移动 + 上肢」和「全身运动控制」都支持 Mac 限速、限距的 DeepSeek 单次指令。

## 硬件配置

**完整示教采集**使用一台 G1、机载 PC2、一对灵巧手、三台 USB 相机和一台 Vision Pro。**模型抓放**可在 PC2、Mac 或 Windows 上推理。单图模型读取头部广角，三图模型还读取左右腕相机。模型同时使用双臂与双手状态，无需佩戴头显。

### 机器人与遥操设备

| 设备 | 数量 | 配置与用途 |
| --- | ---: | --- |
| Unitree G1 | 1 台 | 29 自由度版本，双臂各 7 轴。读取全身关节、机身 IMU 和电池状态，控制双臂与灵巧手。配套[运动学模型](robot_cpp/assets/README.md) |
| 机载开发计算机 PC2 | 1 台 | 实测为 NVIDIA Jetson Orin NX，ARM64、Ubuntu 20.04、L4T R35.3.1。通过 Unitree SDK2 和 Cyclone DDS 接入机器人，运行 [C++ 机载服务](robot_cpp/README.md) |
| BrainCo Revo 2 灵巧手 | 左右各 1 只 | 每手 6 路电机。采集十指触觉需使用[电容触觉版](G1Controller/docs/Tactile.md)并启用触觉采样 |
| USB 转串口接口 | 2 路 | 每只手独占一路，接入 PC2，由[灵巧手串口桥](robot_cpp/g1_visualizer_hand_bridge/README.md)读写。另需匹配机载架构的 BrainCo Stark SDK |
| Apple Vision Pro | 1 台 | 用于手部遥操，当前工程部署目标为 visionOS 2.0。使用头显内置追踪，需要手部追踪、世界感知和本地网络权限 |
| 局域网设备 | 1 套 | 头显经 Wi-Fi 接入可访问 PC2 的局域网。Mac 可经 Wi-Fi 或千兆以太网连接，无网口时可用 USB 千兆网卡。控制网络需与公网隔离 |
| 录制存储 | 按时长配置 | PC2 本地磁盘持续写入三路原始 MJPEG 与传感器记录，Mac 需为选中下载的录制留出空间。可按一次短录制的实际容量估算[存储需求](robot_cpp/docs/EPISODES.md) |
| 供电与现场安全设备 | 1 套 | 准备机器人和头显的配套电池、充电设备、机器人及双臂的独立支撑和可用的硬件急停。软件急停不能替代硬件急停 |

### 三路相机

每个机位配 **1 台 USB 鱼眼相机、固定支架和数据线**。PC2 通过 Linux V4L2 采集，每路必须支持 **1920 × 1080 MJPEG**。下表给出实验室接线和 Mac 默认预览设置，实际帧率取决于相机输出、USB 带宽和网络。

| 安装位置 | 设备名 | PC2 默认 USB 路径 | Mac 目标帧率 | 用途 |
| --- | --- | --- | ---: | --- |
| 头部前向广角 | `front` | `3.4` | 60 fps | 头显与 Mac 预览、示教录制、模型输入 |
| 机器人左手腕 | `left` | `2.1.2` | 30 fps | 左手近景预览与录制 |
| 机器人右手腕 | `right` | `2.1.4` | 30 fps | 右手近景预览与录制 |

PC2 需同时接入三路相机和两路手部串口。若使用 USB 集线器，请核对供电和并发带宽。更改接线后在[机载配置](robot_cpp/config/server.example.json)中核对 `devices`。更换镜头或移动支架后，请重新核对[每路内参与手眼外参](G1Controller/docs/Cameras.md)。机载推理使用的[前向标定](G1Controller/docs/N1.7-DUAL-VLA.md)需单独更新。

### 开发、推理与可选传感器

| 用途 | 设备与配置 |
| --- | --- |
| 构建应用、监测与回放 | 1 台 Mac。控制台要求 macOS 14 或更高版本，构建头显应用还需带 visionOS SDK 的 Xcode。已部署的头显可独立遥操 |
| Windows 控制台 | 1 台 Windows x64 电脑，建议使用支持 WebGL 2 的显卡驱动。使用 [G1ControllerWin](G1ControllerWin/) 时可选 PC2 推理或 Windows 本机 CUDA / CPU 推理 |
| Mac 本机 VLA | 使用支持 Metal 的 Apple Silicon Mac 和 LibTorch MPS。本项目实测配置为 Apple M5、24 GB 统一内存。左右手模型文件各约 9.4 GiB，权重需另行部署 |
| 机载 VLA | 复用 PC2 的 Jetson GPU，实测环境为 CUDA 11.4 和 LibTorch。[启动程序](robot_cpp/tools/native_n17/jetson_run.py)要求启动时至少有 **8 GiB 可用内存**。两种推理位置任选其一 |
| 深度与点云采集（可选） | 1 台 Intel RealSense D435 或 D435i，供[独立采集进程](robot_cpp/docs/VISION.md#realsense-发布进程)采集彩色和深度数据。它独立于上述三路 USB 相机 |
| 激光雷达采集（可选） | 1 台能发布兼容点云的激光雷达。[兼容采集配置](robot_cpp/legacy/sensors.example.json)示例使用 Livox MID-360 的 DDS 话题，按实际设备核对发布源。常规遥操和 N1.7 推理均无需雷达 |

## 系统架构与模块导航

![Vision Pro、Mac 与 VLA 推理进程通过 PC2 连接 G1、BrainCo 双手和三路相机](robot_cpp/docs/images/system.svg)

| 我想做什么 | 从这里开始 |
| --- | --- |
| 用双手遥操机器人 | [Vision Pro 客户端](G1TeleopAVP/README.md) |
| 手动调节关节、切换模式或控制移动 | [G1Controller 手动面板与 Mac、PC2 API](G1Controller/docs/ManualControl.md) |
| 查看关节、触觉和相机画面 | [Windows 控制台](G1ControllerWin/) · [Mac 控制台](G1Controller/README.md) · [相机标定](G1Controller/docs/Cameras.md) |
| 配置机器人、排查动作未执行的原因 | [PC2 机载服务](robot_cpp/README.md) · [运动控制](robot_cpp/docs/MOTION.md) |
| 录制示教、查看急停片段或导出数据 | [录制资料库](G1Controller/docs/Library.md) · [机载数据格式](robot_cpp/docs/EPISODES.md) |
| 运行抓放模型 | [模型部署与操作](G1Controller/docs/N1.7-DUAL-VLA.md) · [原生推理程序](robot_cpp/tools/native_n17/README.md) |

## Vision Pro · 手部遥操

[G1TeleopAVP](G1TeleopAVP/) 采集头显位姿、双腕姿态和手指骨架。操作员可以在沉浸空间查看机器人头部广角画面，控制跟随、暂停、回位和录制。关闭画面只停止当前预览，手部追踪可以继续。

| 头显连接面板示例 | 从机器人视角观察抓取目标 |
| :---: | :---: |
| ![visionOS 连接面板](G1TeleopAVP/docs/01-connected.png) | ![机器人相机画面中的桌面与水瓶](G1TeleopAVP/docs/02-robot-camera.png) |

在 Xcode 中打开 [G1Teleop.xcodeproj](G1TeleopAVP/G1Teleop.xcodeproj)，配置签名、配对信息和设备权限。操作步骤见[跟随、暂停与回位](G1TeleopAVP/README.md#43-跟随暂停与回位)。

## Mac · 手动控制、监测、标定与回放

[G1Controller](G1Controller/) 用三维模型显示 29 轴关节反馈。操作员可以查看双手 12 路电机和指尖触觉，检查设备电量、通信状态及双臂持位结果。

| 概览与软件急停 | 录制资料库与逐帧回放 |
| :---: | :---: |
| ![概览示例，显示机器人姿态和设备状态](G1Controller/docs/Overview.png) | ![资料库示例，显示三路画面、时间轴与关节数据](G1Controller/docs/Library.png) |

以上两张图使用界面测试数据。实际可用通道取决于设备反馈。

- **[手动控制](G1Controller/docs/ManualControl.md)**　面板、Mac 和 PC2 的 API 均可直接切换「仅上肢」「移动 + 上肢」「全身控制」和「全身运动控制」，无需遥控器。移动模式可主动站立并进入原厂常规步态，启动前须确认双脚着地并做好防倒保护。全身模式可控制 29 个身体关节和双手 12 路电机，没有步态平衡，需独立悬挂。使用加减按钮或滑块调角，同时查看实际角和目标角。
- **相机标定**　头部广角、左腕和右腕分别配置标定文件、预览帧率与画质。应用内置一套默认参数，更换镜头或安装位置后应重新核对[内参与手眼外参](G1Controller/docs/Cameras.md)。
- **模型操作**　在「VLA 任务」中直接填写模型指令，配置操作手、运行位置与 Mac、PC2 各自的模型目录。在概览选中任务，点击「启动」加载模型。预热完成后核对指令，点击「发指令」开始执行。「摆回模型起始姿态」会移动双臂并复位双手，「垂臂至两侧」只调整双臂。
- **下载与回放**　在「录制资料库 → 机器人」勾选一条或多条录制，点「下载所选」。完成后切换到「本机」，按时间对照相机、关节与手部反馈。回放不会向机器人发送动作。删除本机或机载录制时，只将所选位置的副本移到相应的废纸篓。

在装有 Xcode 的 Mac 上，从仓库根目录构建并打开应用。

```sh
cd G1Controller
./scripts/build.sh
open ./G1Controller.app
```

## Windows · G1ControllerWin

[G1ControllerWin](G1ControllerWin/README.md) 提供手动控制、三维姿态、三相机预览与标定、机载和本机 VLA、录制下载与回放，以及本机手动控制 API。参见 [Windows x64 便携包构建与安装](G1ControllerWin/README.md#从源码构建)。

![G1ControllerWin 在开发环境中的未连接概览](G1ControllerWin/docs/Overview.png)

## PC2 · C++ 机载控制

[robot_cpp](robot_cpp/README.md) 的主进程 `g1_server` 接收头显追踪，解算双臂关节目标、映射手指动作，并通过 Unitree SDK2 与 Cyclone DDS 读写机器人。头显正在跟随或回位时，服务拒绝 API 动作。双臂已启用且确认持位后，模型客户端根据 `api_available` 判断能否接管。手动控制使用[独立会话和关节权限](G1Controller/docs/ManualControl.md#写入协议)，Mac 和 PC2 共享同一份机载状态。

![头显跟随、API 目标与软件急停分别经过机载控制器的处理流程](robot_cpp/docs/images/control.svg)

**真机操作前请确认独立支撑、活动范围和硬件急停。** 软件急停会撤销运动授权并请求持位。收到回执后仍要检查双臂反馈。回位没有自动避障，垂臂完成也不能单独作为断电依据。

开发入口包括 [PC2 构建选项](robot_cpp/README.md#linux-pc2-构建选项)、[配置示例](robot_cpp/config/server.example.json)和[写入异常排查](robot_cpp/README.md#写入异常排查)。默认构建关闭硬件后端。

## PC2 · 三路采集与急停记录

Mac 概览的「数据录制」与头显的「开始录制」控制同一个机载会话。PC2 按各相机的实际帧率保存三路原始图像，并以约 30 Hz 记录全身关节、IMU、双手电机、触觉和动作。调低预览画质不会改变原始录制。

![三路 USB 相机分别用于实时预览、手动录制和最近 30 秒的急停缓存](robot_cpp/docs/images/recording.svg)

服务启动后持续缓存最近 **最多 30 秒**。收到 Mac 或头显的软件急停请求后，PC2 在后台另存片段。启动时间较短或缓存不足时片段可能更短，直接断电不会触发保存。

Mac 不会自动下载录制。在概览点「查看机载录制」，可从列表中选择普通录制和「急停保存」片段。[下载与续传步骤](G1Controller/docs/Library.md#下载机载录制)适用于两类记录。

[录制格式与 LeRobot v2.1 导出](robot_cpp/docs/EPISODES.md)说明了原始图像索引、传感器时间戳、丢帧统计和转换结果。

## GR00T N1.7 · 抓放推理

[g1_stage_c](robot_cpp/tools/native_n17/) 是独立推理进程。Mac 使用 LibTorch MPS，PC2 可使用 LibTorch CUDA。两处择一运行，模型权重需单独部署。

![N1.7 使用单路前向图像和 26 维状态，诊断与执行使用不同接口](robot_cpp/docs/images/inference.svg)

当前模型使用**一张前向图像**和双臂、双手组成的 26 维状态。Mac 在推理前按前向内参校正图像。腕部画面用于监看和录制，不进入该模型。诊断接口只返回预测信息，执行接口另行检查控制权限、观测时效与关节偏差。详见[模型接口](robot_cpp/docs/N17.md)。

## 兼容模块 · G1 关节跟随

[G1TeleopJointFollow](G1TeleopJointFollow/README.md) 是使用独立 Xcode 工程和协议的早期客户端。[g1-legacy](robot_cpp/legacy/README.md) 为它提供设备发现、控制面板与同步采集。使用上面的 G1TeleopAVP 时无需启动这些兼容组件。

![旧版关节跟随客户端的设备发现、面板转发和文件归档](robot_cpp/docs/images/legacy.svg)
