# G1 机载服务 · C++17

PC2 上的 `g1_server` 协调头显跟随、Mac 操作和模型动作。控制进程持有机器人反馈和写入权限。相机采集、数据写盘与模型推理分别运行，推理进程通过回环接口获取观测。

![PC2 与两个客户端、模型和机器人硬件的连接](docs/images/system.svg)

| 使用方 | 接口 | 源码与说明 |
| --- | --- | --- |
| Vision Pro | WSS 8012 位姿、HTTP 8099 状态与操作 | [追踪和操作协议](docs/VISION.md) · [vision.cpp](src/vision.cpp) |
| Mac 与模型 | 127.0.0.1:8765，Mac 经 SSH 转发 | [权限与交接](docs/MAC.md) · [http.cpp](src/http.cpp) |
| 手动关节与移动 | PC2 回环 8765、Mac 回环 18796，路径 `/v1/manual/` | [面板、会话与 API](../G1Controller/docs/ManualControl.md) · [manual.cpp](src/manual.cpp) · [gait.cpp](src/gait.cpp) |
| 两端实时预览 | WSS 8102，证书指纹与配对令牌 | [采集线程](src/cameras.cpp) · [标定说明](../G1Controller/docs/Cameras.md) |
| G1 与 BrainCo | Unitree SDK2、Cyclone DDS、手部串口桥 | [硬件后端](src/dds_device.cpp) · [手部驱动](g1_visualizer_hand_bridge/README.md) |

## 双臂控制与急停

![头显跟随、API 动作和软件急停的处理路径](docs/images/control.svg)

[运动模块](docs/MOTION.md) 根据双腕目标解算两侧各 7 个关节，并将手部姿态映射到两只灵巧手。[控制器](src/control.cpp) 负责持位、回位、目标校验和动作授权。状态更新目标为 30 Hz，底层写入线程目标为 250 Hz。

- **头显跟随**　Vision Pro 可以独立操作。跟随或回位期间，服务拒绝其他来源的上肢目标。头显自定义回位保存 14 轴实测角，回位时不控制手指。
- **Mac 与模型**　Mac 可单独请求启用双臂。模型目标需要双臂已启用、持位已确认且允许接管。模型起始姿态同时复位双手，垂臂预设只控制双臂。
- **手动控制**　Vision Pro 和 Mac 可独立选择四种模式、显式接管空闲会话或由持有者退出。面板与 API 共用独占的手动会话。[直接切换模式](../G1Controller/docs/ManualControl.md#直接切换模式)由 PC2 管理原厂服务、步态和低层控制权交接，无需遥控器。仅上肢模式可调双臂和双手。全身模式可调 41 轴，不提供平衡控制。切换前请按[控制权交接步骤](../G1Controller/docs/ManualControl.md#在低层与原厂运动服务之间交接)分别核对双脚着地、防倒保护或独立悬挂条件。
- **移动 + 上肢**　切换时机器人可主动站立，进入原厂常规步态后由原厂控制双腿和平衡。PC2 通过 `rt/arm_sdk` 控制双臂，并以接管时的实测角保持腰部三轴（12–14）。[手动状态接口](../G1Controller/docs/ManualControl.md#读取状态字段)提供 `waist_hold` 和 `waist_error_deg`。里程计中断时立即请求停步。若常规步态、关节反馈和会话仍有效，短暂保持腰臂，恢复后不会自动续走。
- **全身运动控制**　`sport` 只控制原厂步态，交还腰部和双臂。与 `mobile` 共用点动、定距及 DeepSeek 限速限距。见[四种模式、头显跟随与机载密钥配置](docs/ASSISTED.md)。
- **移动和转向速度**　[点动和定距指令](../G1Controller/docs/ManualControl.md#定距移动和点动)可选 `speed_m_s`（0.06–0.30 米/秒，默认 0.15）和 `turn_deg_s`（7–35 度/秒，默认 17）。横移上限为所选平移速度的 2/3。
- **重新接管**　头显持有模式时请在目标模式上确认接管。其他 API 客户端占用手动会话或出现可恢复故障时，先确认现场安全、实机静止和反馈稳定。核对 `GET /v1/manual/status` 返回的 `retake_available`、`retake_reason` 和 `retake_mode`，再通过面板右上角或 [`POST /v1/manual/retake`](../G1Controller/docs/ManualControl.md#通过-api-重新接管)接管。PC2 在控制通道连续时从最后发布的目标平滑对齐，新启用轴以实测姿态为起点，不重放旧动作，不切换硬件模式，不清除急停或严重故障。
- **急停**　收到软件急停后，控制器取消当前动作、请求持位并拒绝新动作。检查 `hold_confirmed` 和实机状态。恢复待命不会自动继续跟随。详见[三端操作](../SUPERVISED.md)。

## 相机与数据采集

![PC2 采集三路原图，分别生成预览、手动录制和急停记录](docs/images/recording.svg)

三台 USB 相机独立采集 1920 × 1080 MJPEG。Vision Pro 只请求前向画面。Mac 可分别查看头部、左腕和右腕预览，选择 10、30 或 60 fps 和画质。实际帧率受设备与链路限制。

[录制器](src/episode.cpp) 将全身关节、IMU、手部电机和触觉写入 `sensors.jsonl`，将相机原始帧索引写入 `images.jsonl`。手动录制使用同一机载会话，软件急停从独立缓存保存最近最多 30 秒。检查 `ready.json` 确认缺失情况。可选的 `g1_lerobot` 用于[数据集转换](docs/EPISODES.md)。

## 模型接入

![模型观测、诊断和动作执行分开处理](docs/images/inference.svg)

[GR00T N1.7](docs/N17.md) 由独立的 [g1_stage_c](tools/native_n17/README.md) 运行。配置示例默认关闭模型和执行权限。`/v2/n17/observation` 返回前向图像和状态，`prediction` 只做诊断。启用 `target` 后，控制器检查观测时间、控制权和关节偏差，按时间插值执行有效的 16 步动作序列。

## 兼容组件

![兼容服务的发现、面板与采集进程](docs/images/legacy.svg)

早期 [G1TeleopJointFollow](../G1TeleopJointFollow/README.md) 使用 [g1-legacy](legacy/README.md) 提供发现、8090 面板和 8091 采集。可选的 [g1_teleimager](docs/VISION.md#realsense-发布进程) 为独立采集提供 RealSense 数据。新版头显无需启动这些组件。

## 写入异常排查

头显画面可以在控制器锁定后继续更新。若控制状态为 `stopped` 且原因为 `writer_failed`，先核对实际支撑与 `hold_confirmed`。驱动仍可能在尝试持位。写入失败不会自动解锁或恢复跟随。

- PC2 本地心跳的 `FIRST_WRITE_FAULT` 保存本进程第一次写入异常，含阶段、来源、是否重发、耗时、14 轴目标及实测角、力矩、反馈年龄和已发布的通道。后台线程同时将这条记录写入服务日志，可用 `journalctl -b -u g1-runtime@standby.service -g first_write_fault` 查询。DDS 发布成功不保证电机已经到位。
- `WRITE_FAULTS` 和 `LAST_WRITE_FAULT` 分别给出失败次数与最近的失败阶段。重点区分 `arm_command_bounds`、`arm_dds`、左右手 DDS 写入、反馈过期和各阶段超时。`ACK_PEAK_MS` 只统计成功发布的耗时。本地心跳另报丢帧和恢复次数。20 ms 仍是写入超时判据，单次超时的处理取决于实际发布阶段。
- 合法目标转为单精度时如果向外舍入越界，只向限位内移动一个相邻单精度值，并再次校验。实测角、原始目标或力矩不合法时继续拒绝整帧。
- 头显模式中，任一只手的反馈在写入前达到 150 ms 就跳过本对手指指令，清掉待重发的旧指令并计入本地 `VISION_HAND_SKIPS`。后续有效新帧可以继续驱动手指。带手指目标的 API 仍要求双手反馈有效。

## 构建与本地验证

以下命令从 `robot_cpp/` 运行。需要 CMake、C++17 编译器、Boost.Asio / Beast 头文件、Eigen3、libxml2、OpenSSL、libcurl、ZeroMQ、libjpeg-turbo 的开发包。已附带 [nlohmann/json 3.11.3](vendor/nlohmann/LICENSE.MIT)。使用非系统路径安装依赖时可设置 `CMAKE_PREFIX_PATH`。

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DG1_WITH_LEGACY=ON
cmake --build build -j 4
ctest --test-dir build --output-on-failure
python3 -B tests/config_check.py --build build
```

最后一条是可选的离线 CLI 检查，需要 Python 3 和 openssl 命令行，使用临时证书与随机令牌。上面的测试不会连接机器人。[三份 URDF](assets/) 随本目录提供。使用外部模型时可配置 `-DG1_ASSETS=/path/to/assets`，并为 CLI 测试另加 `--assets /path/to/assets`。可用 Swift 源码完成[状态与急停互测](docs/MAC.md)和[图传、录制、回位互测](docs/VISION.md)。这些扩展测试需要自己的历史样本，仓库中不附带图像和机器人数据。

### Linux PC2 构建选项

| CMake 开关 | 开启时额外需要 |
| --- | --- |
| `G1_WITH_DDS` | PC2 架构对应的 [Unitree SDK2](https://github.com/unitreerobotics/unitree_sdk2) 和所带 DDS 库，含 CMake 包配置 |
| `G1_WITH_REALSENSE` | 可选独立发布器，依赖 librealsense2。前视遥操无需此组件 |
| `G1_WITH_TENSORRT` | CMake 3.18+、TensorRT、CUDA Runtime、libcurl 开发文件。增加独立 `g1_stage_c`，不在控制线程做推理 |
| `G1_WITH_LEROBOT` | Apache Arrow C++、Parquet C++、运行时可用的 FFmpeg 与 libx264 |
| `G1_WITH_LEGACY` | 旧版独立服务。发现使用 avahi-browse，ICU 可选 |
| `G1_LEGACY_ROS1` | 仅原激光雷达使用 ROS 1 时开启，依赖 Catkin、roscpp 和 sensor_msgs |

```sh
cmake -S . -B build-pc2 -DCMAKE_BUILD_TYPE=Release \
  -DG1_WITH_DDS=ON \
  -DG1_WITH_LEROBOT=ON -DG1_WITH_LEGACY=ON
cmake --build build-pc2 -j 2
ctest --test-dir build-pc2 --output-on-failure
cmake --install build-pc2 --prefix "$PWD/build-pc2/stage"
```

上例仅将可执行文件、三份运动学 URDF 和配置示例放入临时发布目录。设备配对目录、SSH 文件、手部串口服务和真实配置来自原设备。交叉链接成功不能证明目标系统的 glibc、libstdc++、DDS 和传感器库兼容，部署前应使用目标环境复编。

## 配置与迁移

1. 以 [server.example.json](config/server.example.json) 为起点，按实际安装路径填写。将 `assets` 指向包含 `g1/` 和 `brainco_hand/` 的目录，示例使用 `/opt/g1/robot_cpp/assets`。地址使用文档网段占位，`bind` 要改为 PC2 原监听地址，`interface` 对应实际 DDS 网卡。沿用 `keys/peers.json` 中的头显与诊断地址，格式见 [peers.example.json](config/peers.example.json)。同名环境变量可覆盖。8099 的地址限制依赖可信隔离网络。
2. Mac 客户端继续读取 `~/.config/g1-controller/mac.token`。保留整个私有目录及其权限、开机姿态签名和维护锁。只有全新安装才可用 `g1_server --init-keys ABSENT_DIRECTORY` 生成两份独立角色令牌，目录已存在时拒绝覆盖。首次安装没有可信启动姿态时，可在跟随中设定自定义回位姿态。
3. `vuer_cert`、`vuer_key` 指向原 Vuer 证书和私钥。保留 `usb_dir` 下的 `cert.pem`、`key.pem` 和 `token`。`devices.front`、`devices.left`、`devices.right` 可指定设备路径或 `auto`，分别匹配 USB 3.4、2.1.2、2.1.4。省略腕部配置时自动匹配。
4. 确认 `raw_dir`、`dataset_dir` 和 `task` 与原任务匹配。若要自动转换，将 `converter` 设为编译后的 `g1_lerobot` 绝对路径。空值只保留原始记录。触觉继续由唯一的 BrainCo 串口进程写入 `tactile_dir`。
5. 保持 `mac_stop_only=true`、`vision_independent=true` 和 `n17_targets=false`。前两项缺省为真。即使旧配置只设置了 `vision_independent=false`，启用 `mac_stop_only` 仍会让头显独立遥操。需要兼容旧监督客户端时，见[旧版兼容](docs/MAC.md#旧版兼容)。N1.7 的两种部署方式、接口、标定和超时见[模型说明](docs/N17.md)。
6. 先在服务账户下运行离线检查。该命令验证配置、凭据、证书与私钥、URDF 以及已启用的模型统计，不会启动 DDS、相机或网络，也不检查实际权重和硬件。

```sh
./build-pc2/stage/bin/g1_server --check "$HOME/.config/g1-controller/server.json"
```

[待命服务示例](deploy/g1-runtime@standby.service) 和 [头摄服务示例](deploy/teleimager.service) 仅供核对。生产入口是 `g1_server --serve CONFIG`。主进程合并原待命、8099 启动器和 8102 USB 服务。不要与原写入进程、同端口服务或占用同一相机的进程同时运行。保留原 Bonjour 广播、串口和 SSH 配置。只有以同一 systemd 待命单元及匹配的重启策略运行时，维护重启才可用。回滚时先确认新进程全部退出，再恢复原服务与配套配置。

正式切换前应在现场分阶段验收，先检查时间同步、只读状态和相机，再由具备现场停机条件的操作人员核对运控交接、头显与 API 交接、失联保持、急停、回位、手指方向、录制、负载和时延。不要用自动动作作为连通性测试。

## 运行依赖

主服务与原生推理程序运行时不调用 Python。模型一次性导出、差分测试和可选参考客户端仍使用 Python。使用 Mac 客户端时，PC2 仍需系统 `python3` 和 `ss` 供 SSH 读取凭据和统计流量。仓库不包含配对材料、模型权重、引擎或原始录像。
