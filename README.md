# G1TeleopProject

**WHU Embodied AI Lab · Unitree G1 双臂遥操与示教采集**

操作员用 Apple Vision Pro 驱动 G1 双臂和 BrainCo 灵巧手。机器人上的 PC2 负责运动控制、三路相机采集和数据保存。Mac 可以查看实时反馈、回放示教数据，也可以运行 GR00T N1.7 模型。使用头显独立遥操时，无需打开 Mac。

![Vision Pro、Mac 与 VLA 推理进程通过 PC2 连接 G1、BrainCo 双手和三路相机](robot_cpp/docs/images/system.svg)

| 我想做什么 | 从这里开始 |
| --- | --- |
| 用双手遥操机器人 | [Vision Pro 客户端](G1TeleopAVP/README.md) |
| 查看关节、触觉和相机画面 | [Mac 控制台](G1Controller/README.md) · [相机标定](G1Controller/docs/Cameras.md) |
| 配置机器人、排查动作未执行的原因 | [PC2 机载服务](robot_cpp/README.md) · [运动控制](robot_cpp/docs/MOTION.md) |
| 录制示教、查看急停片段或导出数据 | [录制资料库](G1Controller/docs/Library.md) · [机载数据格式](robot_cpp/docs/EPISODES.md) |
| 运行抓放模型 | [模型部署与操作](G1Controller/docs/N1.7-DUAL-VLA.md) · [原生推理程序](robot_cpp/tools/native_n17/README.md) |

## Vision Pro · 手部遥操

[G1TeleopAVP](G1TeleopAVP/) 采集头显位姿、双腕姿态和手指骨架。操作员可以在沉浸空间查看机器人头部广角画面，控制跟随、暂停、回位和录制。关闭画面只停止当前预览，手部追踪可以继续。

| 头显连接面板示例 | 从机器人视角观察抓取目标 |
| :---: | :---: |
| ![visionOS 连接面板](G1TeleopAVP/docs/01-connected.png) | ![机器人相机画面中的桌面与水瓶](G1TeleopAVP/docs/02-robot-camera.png) |

在 Xcode 中打开 [G1Teleop.xcodeproj](G1TeleopAVP/G1Teleop.xcodeproj)，配置签名、配对信息和设备权限。操作步骤见[跟随、暂停与回位](G1TeleopAVP/README.md#43-跟随暂停与回位)。

## Mac · 监测、标定与回放

[G1Controller](G1Controller/) 用三维模型显示 29 轴关节反馈。操作员可以查看双手 12 路电机和指尖触觉，检查设备电量、通信状态及双臂持位结果。

| 概览与软件急停 | 录制资料库与逐帧回放 |
| :---: | :---: |
| ![概览示例，显示机器人姿态和设备状态](G1Controller/docs/Overview.png) | ![资料库示例，显示三路画面、时间轴与关节数据](G1Controller/docs/Library.png) |

以上两张图使用界面测试数据。实际可用通道取决于设备反馈。

- **相机标定**　头部广角、左腕和右腕分别配置标定文件、预览帧率与画质。应用内置一套默认参数，更换镜头或安装位置后应重新核对[内参与手眼外参](G1Controller/docs/Cameras.md)。
- **模型操作**　在「N1.7 模型」中选择推理主机和抓放侧。「摆回模型起始姿态」会移动双臂并复位双手，「垂臂至两侧」只调整双臂。
- **示教回放**　在「录制资料库」按时间对照相机、关节与手部反馈。回放不会向机器人发送动作。

在装有 Xcode 的 Mac 上，从仓库根目录构建并打开应用。

```sh
cd G1Controller
./scripts/build.sh
open ./G1Controller.app
```

## PC2 · C++ 机载控制

[robot_cpp](robot_cpp/README.md) 的主进程 `g1_server` 接收头显追踪，解算双臂关节目标、映射手指动作，并通过 Unitree SDK2 与 Cyclone DDS 读写机器人。头显正在跟随或回位时，服务拒绝 API 动作。双臂已启用且确认持位后，客户端再根据 `api_available` 判断能否接管。

![头显跟随、API 目标与软件急停分别经过机载控制器的处理流程](robot_cpp/docs/images/control.svg)

**真机操作前请确认独立支撑、活动范围和硬件急停。** 软件急停会撤销运动授权并请求持位。收到回执后仍要检查双臂反馈。回位没有自动避障，垂臂完成也不能单独作为断电依据。

开发入口包括 [PC2 构建选项](robot_cpp/README.md#linux-pc2-构建选项)、[配置示例](robot_cpp/config/server.example.json)和[写入异常排查](robot_cpp/README.md#写入异常排查)。默认构建关闭硬件后端。

## PC2 · 三路采集与急停记录

Mac 概览的「数据录制」与头显的「开始录制」控制同一个机载会话。PC2 按各相机的实际帧率保存三路原始图像，并以约 30 Hz 记录全身关节、IMU、双手电机、触觉和动作。调低预览画质不会改变原始录制。

![三路 USB 相机分别用于实时预览、手动录制和最近 30 秒的急停缓存](robot_cpp/docs/images/recording.svg)

服务启动后持续缓存最近 **最多 30 秒**。收到 Mac 或头显的软件急停请求后，PC2 在后台另存片段。同步完成后，在 Mac 资料库中搜索「急停保存」即可查看。启动时间较短或缓存不足时片段可能更短，直接断电不会触发保存。

[录制格式与 LeRobot v2.1 导出](robot_cpp/docs/EPISODES.md)说明了原始图像索引、传感器时间戳、丢帧统计和转换结果。

## GR00T N1.7 · 抓放推理

[g1_stage_c](robot_cpp/tools/native_n17/) 是独立推理进程。Mac 使用 LibTorch MPS，PC2 可使用 LibTorch CUDA。两处择一运行，模型权重需单独部署。

![N1.7 使用单路前向图像和 26 维状态，诊断与执行使用不同接口](robot_cpp/docs/images/inference.svg)

当前模型使用**一张前向图像**和双臂、双手组成的 26 维状态。Mac 在推理前按前向内参校正图像。腕部画面用于监看和录制，不进入该模型。诊断接口只返回预测信息，执行接口另行检查控制权限、观测时效与关节偏差。详见[模型接口](robot_cpp/docs/N17.md)。

## 兼容模块 · G1 关节跟随

[G1TeleopJointFollow](G1TeleopJointFollow/README.md) 是使用独立 Xcode 工程和协议的早期客户端。[g1-legacy](robot_cpp/legacy/README.md) 为它提供设备发现、控制面板与同步采集。使用上面的 G1TeleopAVP 时无需启动这些兼容组件。

![旧版关节跟随客户端的设备发现、面板转发和文件归档](robot_cpp/docs/images/legacy.svg)
