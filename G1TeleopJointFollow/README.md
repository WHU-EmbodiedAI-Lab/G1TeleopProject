# G1 关节跟随

这是给宇树 G1 和 BrainCo 灵巧手使用的 Vision Pro 客户端副本。Xcode 工程与 scheme 均为 `G1TeleopJointFollow`，App 名为「G1 关节跟随」，Bundle ID 为 `com.yifan.G1TeleopJointFollow`。同一仓库的 G1TeleopAVP 目录保留原版工程。

## 自动连接与同步录制

在机器人上部署 [开机待命服务](../robot_cpp/legacy/README.md)，并在 App 配置本机令牌。打开 App 后，机器人会发现头显并配对。录制前可选择机器人目录、填写名称。沉浸面板支持启停和断点续传。各数据源、权限及企业相机配置见 [录制说明](docs/同步录制.md)。

![兼容服务的发现与同步录制](../robot_cpp/docs/images/legacy.svg)

## 在 Vision Pro 体验

用 Xcode 打开 `G1TeleopJointFollow.xcodeproj`，选择实体 Vision Pro 作为运行目标。使用已有的机器人端遥操服务及控制面板。连接后，默认设置为「掌面跟随」和「BrainCo 屈伸」。如要在相同硬件上做对比，把「手指映射」切换为「原始指尖」。

- **翻腕**。App 从掌面骨点计算双腕朝向，腕的位置继续来自 ARKit。测试时把腕的位置尽量固定，分别翻掌和转腕，观察旋转是否跟随。
- **手指**。程序用可见的指节计算弯曲和拇指对掌，再根据左右 BrainCo 手模型换算指尖目标。指尖接近拇指时保留实际间距和方向，让机器人现有的 DexPilot 识别捏合和松开。可以先逐根屈伸，再测试张手、握拳和拇食指捏合。
- **观察机器人反馈**。如需区分动作指令和电机实际反馈，可在 PC2 的 `tv` 环境中运行 `python tools/observe_hand_follow.py --interface br0 --seconds 15`。它订阅双腕与两只灵巧手的指令、状态，分别显示每个通道的变化幅度与样本数。

## 离线验证

腕部姿态测试使用生产代码，覆盖左右手、旋转和遮挡恢复。在工程目录运行如下命令。

```sh
swiftc Shared/PalmWristFrame.swift tools/wrist_geometry/main.swift -o /tmp/g1_wrist_check
/tmp/g1_wrist_check
```

手指测试会读取这台机器人软件备份中的左右手 URDF。用自己的实际路径替换最后一项。

```sh
python3 tools/finger_geometry/verify.py ../robot_cpp/assets/brainco_hand
```

真机编译与离线几何测试不能测出设备上的实际转角。机器人侧的动作平滑、关节限位、灵巧手服务和执行器都会影响最终运动。兼容服务的接口和部署见 [g1-legacy](../robot_cpp/legacy/README.md)。
