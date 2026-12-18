# 旧版「G1 关节跟随」兼容服务

这组组件用于现有 `G1TeleopJointFollow` 客户端。新版 `G1TeleopAVP` 使用的 8099 启动器、8012 动捕、8102 相机和 8765 状态与急停接口由主服务提供。以下三个进程不发布电机指令。

| 命令 | 接口 | 用途 |
|---|---|---|
| `g1-legacy panel --config PATH` | HTTP 8090 | 旧版控制台、心跳、系统服务摘要和录制列表。允许的命令由 ZeroMQ IPC 转发给主服务，按当前授权规则执行 |
| `g1-legacy capture --config PATH` | HTTP 8091 | UUID 会话、源时间、心跳续约、六路采集、头显断点续传、SHA-256 核对、归档与中断恢复 |
| `g1-legacy discovery --config PATH` | Avahi 与 TCP | 发现 `_g1-avp._tcp` 的 IPv4 服务，用配对凭据完成双向 HMAC-SHA256 校验 |

![兼容服务模块](../docs/images/legacy.svg)

[会话示例](server.example.json) 和 [传感器示例](sensors.example.json) 放在同一目录。

从 robot_cpp 目录配置 CMake 时加入 `-DG1_WITH_LEGACY=ON`。支持现有 `G1_CAPTURE_CONFIG` 或 `--config` 指定机载 capture.json，依次读取 `token_file`、`state_dir`、`allowed_roots`、`default_root` 及 `sensors_file` 或内联 `sensors`。面板和采集都要求原配对令牌。保留 `REC_WEB_PORT`、`G1_DISCOVERY_INTERFACE` 与 `listen`、`port` 配置。`episode_dir` 可指定旧面板录制列表根目录。`ipc_data`、`ipc_hb` 默认使用旧版抽象 IPC 地址。启动相同实例前应核对现有端口和录制会话，避免两个进程争用同一状态目录。

- `GET /v1/time` 和 `GET /v1/status` 提供原协议的纳秒时钟、活动会话和归档根目录。
- `POST /v1/sessions` 创建或按相同 UUID 查询会话。`GET /v1/sessions/{id}` 返回现有上传大小和采集状态。`POST` 到会话下的 `heartbeat`、`stop`、`finish` 分别处理续约、停止和核对归档。
- `PUT /v1/sessions/{id}/files/{name}?offset=N` 允许按已有大小续传。每次最多 8 MiB，已写入部分必须完全相符。`finish` 逐文件核对长度和 SHA-256，所有未完成的传感器均在 manifest 中保留原因。
- 机器人传感器按原布局写入 `robot/{stream}/index.jsonl` 和可选的 `frames.bin`。深度包保留 Z16 和配对 JPEG，剔除可由标定重新计算的派生点云。按现有设备配置明确指定 `rgb.endpoint` 与 `depth.endpoint`，未提供时默认为本机 55555、55556。
- 机身、双手和 DDS 激光雷达需要 `-DG1_WITH_DDS=ON` 及相应 Unitree SDK2 头和库。缺少 PointCloud2 头时，只将该路标为不可用。若原设备使用 ROS 1 激光雷达，另外启用 `-DG1_LEGACY_ROS1=ON` 并提供 ROS 1 的 `roscpp`、`sensor_msgs` 和 Catkin。未构建的采集通道将明确标记为 unavailable。
- 与旧版相比，本地采集软件版本信息改记 libzmq，保留 Python 与 Git 字段为空。若 CMake 找到 ICU，会将录制名规范化为 NFC，否则保留输入的 UTF-8 字符。发现服务使用系统 `avahi-browse`，面板的服务查询使用 `systemctl show`，两者都不更改系统配置。

## 本地验证

`ctest -R '^legacy$' --output-on-failure` 使用临时目录、临时回环端口、合成帧和本地 ZeroMQ 发布端，校验配对摘要、会话、续传、恢复、目录限制、文件哈希、旧面板和图像归档。原仓库的 Swift `CaptureTransport.swift` 和 `verify_capture_transport.swift` 已在本机通过 C++ 采集服务的时钟、续约、分块续传、空文件和归档检查。该检查关闭了真实传感器。

DDS 采集分支已用 SDK2 交叉编译并链接为 Linux ARM64 可执行文件。未在 PC2 实机验证实际传感器、ROS 1、mDNS、systemd 状态、有线网络和设备上的持续写盘性能。
