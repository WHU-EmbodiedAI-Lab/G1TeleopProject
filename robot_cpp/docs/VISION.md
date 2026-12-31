# Vision Pro 服务端兼容性

![头显与机载服务](images/system.svg)

`include/g1/vision.hpp` 与 `src/vision.cpp` 为纯 C++17 协议层。由宿主提供 TCP、TLS、WebSocket、帧采集、控制器、录制和设备发现。此层不连接设备，不发布 DDS。旧版头手位姿格式继续可用。要消除旧版多摄窗口与重试，需同步升级头显。以下说明针对 G1TeleopAVP。旧版 G1TeleopJointFollow 的 8090、8091 和反向发现协议独立。

| 端口 | 兼容行为 |
| --- | --- |
| WSS 8012 | 根路径。二进制 MessagePack，每条消息一个事件。上行 `HAND_MOVE`、`CAMERA_MOVE`，不发送 `UPSERT` 或 JPEG。 |
| HTTP 8099 | 保留 `GET /health`、`GET /state`、带当前代次和样本号的 `GET /cmd?c=CMD_START.E.S`、`GET /cmd?c=CMD_PAUSE`、`POST /cmd?c=CMD_ESTOP`、`POST /cmd?c=CMD_SET_HOME.E.S`、`POST /cmd?c=CMD_PAUSE_HOME.E.S`、`POST /cmd?c=CMD_PAUSE_MODEL.E.S`、`POST /cmd?c=CMD_PAUSE_SIDES.E.S`、`POST /cmd?c=CMD_RESUME.E.S`、`POST /cmd?c=CMD_RESTART.E.S`、`POST /record/start`、`POST /record/stop`。 |
| WSS 8102 | 沿用原叶证书和 Bearer 配对令牌。提供 `/health` 和 `/v1/camera/front?fps=30&quality=auto`。支持 10、30、60 fps。每帧解码并交付后回复文本 `ack`。 |

## 手动会话与头部移动

头显 1.9.4 在手动上肢模式下读取 `FINGER_FAULT_MASK`、`VISION_START_CODE`（诊断码）、`VISION_START_ISSUE`（提示）和 `VISION_ARMS_ONLY`。手桥已确认发出故障轴停止指令、控制权和静止条件均满足后，头显可显式请求 `GET /cmd?c=CMD_START_ARMS.E.S`。普通开始与仅双臂开始互不替代，PC2 在处理命令时再次校验。E/S 的来源与普通开始一致。新鲜头姿和双手追踪的最大年龄为 150 毫秒。收到成功回执后仍须检查 `START` 与 `VISION_TARGET_FRESH`，后者仅表示手动跟随最近 150 毫秒内收到有效解算目标。详见[手指反馈异常](ASSISTED.md#手指反馈异常)。

配对头显通过 HTTP 8099 发送空正文的 `POST /cmd?c=命令.E.S`，E/S 为新鲜的控制代次与样本号。模式选择使用 `CMD_UPPER`、`CMD_MOBILE`、`CMD_FULL`、`CMD_SPORT`。后两项与退出 `CMD_OFF`、取消进行中的切换 `CMD_CANCEL_MODE` 需要 `MODE_CONTROL_V2=true`。客户端先按[四种模式](ASSISTED.md)确认支撑、地面和现场条件。所有模式请求需要有效头姿。跟随移动用 `CMD_HEAD_ON.E.S` 开启，用不带样本号的 `CMD_HEAD_OFF` 停止。

默认配置允许头显在待命时自行选择模式。其他端持有手动模式时，只有 `VISION_CAN_TAKEOVER=true` 才可确认接管。服务端再次检查会话、动作、静止时间和反馈。手动会话下，`CMD_START` 和 `CMD_START_ARMS` 都要求头显已经持有模式。成功接管会更新代次，原控制端的保活失效。只有当前持有者能普通退出或取消尚未完成的切换。取消请求迟到会被拒绝。已经发给原厂的操作仍需等待实际状态确认。软件急停仍可跨端执行。

头显 1.10.0 只在明确申请后接受同一进程的新代次授权。首次确认窗口为 750 毫秒，PC2 保活期限为 850 毫秒。收到授权后用普通 `CAMERA_MOVE` 同时发送 `manual_runtime` 与 `manual_epoch`，时间戳为单调毫秒。切换和对齐中也要续约。旧轮询不得清除新申请，旧包不能续约新模式，断线不自动恢复。会话暂停不会转交所有权。

`VISION_OWNS_MODE` 表示归属，`MANUAL_READY` 表示模式就绪，`CAN_VISION` 另行判断上肢可用性。`PENDING_MODE` 是硬件切换目标，`MODE_SWITCHING` 包括平滑对齐，`INITIALIZING` 还覆盖 SDK 权重变化。正常退出要核对 `CONTROL_REASON=manual_exit`、模式为 `off`、无持有者及切换已结束。SDK 主动退出可能更新两次代次。

切换响应中的 `ok` 表示请求是否受理。立即拒绝时返回 `reason` 与中文 `msg`。受理后查看 `MODE_PROGRESS`，包括心跳等待 `handoff_wait_lease`、关节平滑对齐 `handoff_smoothing`、双臂稳定等待 `hold_settling` 和站立确认等步骤。若交接中止，查看 `CONTROL_REASON`、`GAIT_REASON` 和可显示的 `MODE_ISSUE`。成功时 `MODE_ISSUE` 为空。客户端使用新代次的实际模式和归属核对结果。

## 重启 PC2 服务

配对头显在现场确认支撑与清场后，发送空正文的 `POST /cmd?c=CMD_SERVICE_RESTART.R.E.T`。三个值来自同一次完整心跳的 `RUNTIME_ID`、`CONTROL_EPOCH` 和 `SERVICE_RESTART_MS`。时间戳是 PC2 的单调毫秒值，最多有效 2 秒。此操作不要求电机样本、头姿或 Mac 在线。旧版 `CMD_RESTART.E.S` 保留此前的待命限制。

PC2 正在运行且由匹配的 systemd 单元托管时才提供新接口。服务受理后撤销动作、请求停步、结束录制并持久化停止标记。重启会中断持位。新进程须保持锁定，操作员需另行确认才可恢复待命。详见[重启流程](../../SUPERVISED.md#重启遥操服务)。

## 宿主约定

- 8012 同时只接纳一条动捕连接。原连接处于跟随、回位或头显持有手动模式时，即使已暂停跟随，新连接也仅收到 `busy` 随即关闭。原连接、姿态缓存和控制代次保持不变。原连接已断开时仍按原有断链保护处理，重连不会自动启动跟随。空闲时允许新连接通过地址校验并成功升级 WebSocket 后替换旧连接，同时清空旧姿态。握手较晚完成的旧连接不能反抢。相机、状态查询与独立 API 动作不受空闲动捕重连影响。
- 完整的 `/state` 心跳和机载诊断心跳都提供累计计数。`TRACKING_BUSY_REJECTIONS` 记录受控期间被拒的连接，`TRACKING_REPLACEMENTS` 记录实际替换，`TRACKING_REPLACEMENT_STOPS` 记录受控期间因强制换流触发的软件急停。
- 新版 Swift 在 8012 握手请求中发送 `X-G1-Hands: xyz32-v1`。当前连接收到相同的确认才使用紧凑格式。每手 16 个腕部矩阵分量加 24 组 XYZ，共 88 个数。没有确认、重连尚未完成或开启手指旋转时保留原 400 个数。MessagePack 中的位姿仍为 float32，两手必须使用相同格式。
- `parse_vuer` 将两种报文统一为原始布局。每手 25×16 个列主序 OpenXR 数字，米制，腕部保留完整位姿，其余关节可用整数 0 占位，只读各自的第 12–14 项平移。手部状态由 `leftState`、`rightState` 提供。头部矩阵在 `value.camera.matrix`。电机控制以服务端接收时刻判断时效，单独的头部事件不能续期手部追踪。运行时先检查头、腕、手部几何和时效，再更新追踪状态。
- `vision_route` 接收原始请求路径、实际对端 IPv4、HTTP 头、仲裁快照、上下文和两个回调。HTTP 层保留原始查询串，拒绝重复头和实际请求体。头显 IP 使用 `context.vision_ip`，诊断端用 `monitor_ip`。诊断端只返回简化快照，本机只读。无地址配置时不会通过缺省地址给局域网客户端授权。沿用原系统的 Bonjour 服务广播 `_g1teleop._tcp` 的 8099 端口和 `path=/state`。
- 传入与 8765 `GET /v1/status` 同一时刻的仲裁状态，以及 `context` 中的布尔 `teleop_port`、`ready`、`recording`、`record_pending`、`stopping`、`initializing` 等。若从缓存读取，传入秒制 `hb_age`。省略仅适合实时快照。录制模块提供 `raw_dir`、`dataset_dir`、`raw_episodes`、`lerobot_episodes` 和 `last_convert`。宿主原子处理 `CMD_*` 字符串，返回 `{"ok":true,"msg":"ok"}` 或带解释的否定回执。回调缺失返回失败。状态和变更在同一串行时序内处理，尤其避免并发录制请求重复翻转状态。
- 客户端状态轮询超时 400 毫秒，要求心跳年龄加请求耗时小于 700 毫秒。准备后须获得新样本。独立模式跟随或回位请求发出后，客户端要在 800 毫秒内看到代次增加一次（最高 2⁵³−1 后回到 1）。重启完成须看到不同的 `RUNTIME_ID`、未激活动作及软件急停或维护锁。头显 `X-G1-Vision-Power` 通过电量回调传入 `VisionPower::record`，仅向 Mac 合并 `snapshot()`，3 秒后清空。摄像头和电机状态不能由电量推断。
- 默认配置在 8099 完整心跳中返回 `G1_SUPERVISED=true`、`MAC_STOP_ONLY=true`、`VISION_INDEPENDENT=true`。第一项标识机载协议，`MAC_ONLINE=false` 表示没有旧式监督心跳，无法据此判断 Mac 是否正在查看状态。头显 1.7.14 在 `CONTROL_PHASE=vision` 且服务就绪时可独立准备双手和手动开始跟随。
- `AUTO_API=true` 表示服务支持[头显和 API 自动交接](MAC.md#头显与-api-交接)。在 `CONTROL_PHASE=api` 时，头显可准备双手，只有机载端受理新的 `CMD_START` 时才会将当前的 API 目标作废并切换为头显跟随。头显跟随和回位期间拒绝 API 目标。
- `CAN_ESTOP=true` 表示支持配对头显单击急停。头显发送空请求体的 `POST /cmd?c=CMD_ESTOP`，无需最近样本或追踪。兼容字段 `MAC_ESTOP=true` 表示来自操作员的软件急停，`ESTOP_SOURCE` 为 `mac` 或 `vision`，分别对应 `mac_stop` 和 `vision_stop_emergency`。`HOLD_CONFIRMED` 单独表示双臂是否达到持位条件。`MAINTENANCE_LOCK` 标识机载维护，其他故障停止通过 `LOCKED` 和状态接口核对。
- 头显的「恢复待命」发送空请求体的 `POST /cmd?c=CMD_RESUME.E.S`。其中 `E` 是 `CONTROL_EPOCH`，`S` 是 `CONTROL_SAMPLE`。仅当 `MAC_STOP_ONLY`、`MAC_ESTOP` 和 `CAN_RESUME` 都为真，且双臂未启动或已确认持位时，才可申请恢复。服务在执行时复核代次、样本时效、录制和落盘状态，拒绝过期请求。此操作不清除维护或故障停止。受理后代次更新，状态回到 `mode=vision`、`reason=vision_resume`，不会继续先前的跟随或回位。下一次跟随需要重新准备双手和手动开始。
- 跟随中双臂连续停稳至少 0.12 秒且未录制时，`CAN_SET_HOME` 允许头显发送 `POST /cmd?c=CMD_SET_HOME.E.S`。服务复核最近 700 毫秒内的同代次样本以及此后是否一直稳定，用当前实测的 14 轴角度保存。手指不参与。仅收到 `ok` 表示受理，随后在同一 `RUNTIME_ID` 内核对 `HOME_REVISION` 与回执 `home_revision` 相等、`HOME_CUSTOM=true`、`HOME_SAVING=false`、`HOME_SAVE_ERROR=false`。
- PC2 在服务的私有配置目录中保存独立签名的 `arm-home-custom.json`。它跨开机生效，优先于 `arm-home.json`。自定义文件损坏时回位不可用，需重新设置。保存成功前的旧样本不能用于前往替换后的姿态。
- `HOME_AVAILABLE` 表示存在回位目标，`HOME_CUSTOM` 区分自定义目标和开机目标。跟随中或原位暂停后重新准备双手并确认持位时，按 `CAN_PAUSE_HOME` 请求回位。自定义回位使用平滑插值并在终点保留重力补偿，不发送手指目标。`RETURN_STATE` 透传控制器的 `return_state`，缺省为 `idle`。回位失去追踪时返回 `interrupted`。PC2 本地心跳的 `LAST_RETURN_INTERRUPTION` 记录最近一次原因，包括 `invalid_tracking`、`tracking_timeout`、`disconnected`、`unsettled`、`cancelled`、`hand_lost` 和 `hand_unconfirmed`。这项历史记录不代表当前状态。
- `CAN_PAUSE_MODEL` 和 `CAN_PAUSE_SIDES` 分别允许请求胸前摆位和垂臂两侧，均要求在头显确认。两者沿用 Mac 的 14 轴模型起始姿态和两侧姿态，不依赖保存的回位目标，也不修改它。胸前摆位还会平滑张开双手，必须有新鲜双手反馈。反馈丢失立即撤销轨迹，未确认张手不报完成。垂臂两侧和普通回位不写手指。三种回位都要求现场确认路径畅通、没有录制或保存任务，且仅受理已配对头显的带代次、样本号的 POST 请求。
- 头显 1.8.0 在确认 PC2 受理前继续原先的有效追踪流，同时发送限定本次回位代次的头姿。拒绝请求不暂停原跟随，若要立即暂停请点「原位暂停」。系统不会自动重试动作。PC2 在新鲜追踪下可从确认持位进入停稳阶段，不复用过期的逆运动学目标。回位中取消、停稳失败或手指反馈异常时，低层控制在实测姿态保留最近已发布的重力支撑。急停及故障保护独立生效。
- `RETURN_HEAD_SUPPORTED=true` 时，1.8.0 在机载端确认受理后只发送带 `return_runtime` 和 `return_epoch` 的 `CAMERA_MOVE`。后者为本次请求预期的新代次。PC2 只在同一进程、同一代次已有活动回位时接收该帧，不更新跟随或准备所需的头手缓存。首次收到有效专用帧后，普通手帧不再为回位续期。头姿不改变目标，不能触发任何动作。
- 专用帧的 `ts` 为查询当前头姿的单调毫秒数。重复、倒序、错误代次和迟到的帧不续期，PC2 使用相对时间约束排队延迟。头显离开沉浸空间或失焦时停止发送。有效追踪超时仍是 250 毫秒。PC2 本地心跳 `RETURN_HEAD_FRAMES` 统计最近一次回位接收的专用帧数，受理下次回位时归零。
- 8102 按叶证书 DER 的 SHA-256 指纹和 Bearer 令牌配对。`front`、`left`、`right` 对应头部广角、左腕和右腕。头显只订阅 `front`。机载录制直接读取原始帧，不占用预览连接。
- 三路 USB 输入使用 1920×1080 MJPEG，预览缩至 848×480。采集线程按设备支持的帧率工作，预览关闭后仍可录制。
- 新请求按 `fps`、`quality` 顺序传参。流畅 `smooth`、均衡 `balanced`、清晰 `detail` 每帧分别限定为 12、20、36 KiB。自动 `auto` 从流畅开始。连续 3 × 目标帧率次确认耗时均低于 0.72 个目标帧周期时升至均衡。连续 3 次超过 1.15 个周期，或一次达到 2 个周期，降回流畅。自动档仅调整本连接的压缩档位。
- 仅传 `fps=30` 或 `fps=60` 默认自动。无参数、仅传 `fps=10` 或旧 `fps=15` 沿用 10 fps 和 24 KiB 的旧缓存。10 fps 最多一帧等确认，30/60 fps 最多两帧，ACK 等待中不堆积待发图像。
- 每个网络连接独立计时，发送时只引用当前 JPEG。无画面或未确认超时为 4 秒，头显正常收到首帧后看门狗为 1.5 秒。错误文本有 `busy`、`offline`、`timeout`。客户端可见或有控制任务时按原周期拉取状态。预览关闭不取消动捕。
- 录制、转换和归档由独立模块执行。保留 LeRobot v2.1 的 41 维状态与动作、Parquet、MP4 和 `modality.json`。本协议层只转发录制请求并报告运行状态。

## 使用真实 HTTP 和 WebSocket 的回环测试

`tests/vision_network.py` 从指定的 G1TeleopAVP 目录直接编译 Swift 客户端，包括 VuerClient、VuerProtocol、RobotClient、VisionGate 和 USBCameraStream。依赖 macOS、Swift、Python 3 和 openssl 命令行，另需预先构建启用测试的 `g1_fixture`。以下变量分别指向头显项目、CMake 构建目录、机器人资产根目录，以及包含 `G1Cola/live01` 的本地实验目录。该归档所需文件为 `state.json` 和 `front.jpg`，归档不会被修改。

```bash
AVP=../G1TeleopAVP
BUILD=build
G1_ASSETS=./assets
# LAB 指向包含 G1Cola/live01 的私有实验目录。
python3 -B tests/preview_network.py --build "$BUILD" --assets "$G1_ASSETS" --lab-root "$LAB"
python3 -B tests/vision_network.py --independent --avp "$AVP" --build "$BUILD" \
  --assets "$G1_ASSETS" --lab-root "$LAB"
```

测试进程在临时目录内生成证书、角色密钥和 USB 配对材料。所有连接使用 IPv4 回环，USB 使用客户端固定的 8102 端口，其他端口动态分配。为了在单机验证头显专属操作，测试进程把 8099 请求来源模拟为文档网段中的指定头显地址。生产服务不会这样做。控制器使用纯内存设备，所有图像通道均来自存档图像，未连接摄像头、DDS 或 G1 硬件。

测试检查临时证书指纹、无效 Bearer 请求、前视解码、腕部路径、8012 无视频下行、逐帧确认、慢客户端与订阅名额，随后通过 Swift 客户端发起跟随、录制和暂停，核对代次变化、Mac 端状态中的头显电量、录制 JPEG 和两侧手臂与手指的状态及动作字段。临时记录和证书随进程清理。此测试不覆盖真实无线环境、Bonjour、头显感知、实体设备时序或实际负载。

上面的 `--independent` 指定新版服务的默认配置。测试检查头显独立跟随、Mac 状态查询不改变跟随代次、旧监督申请被拒绝、录制和暂停。省略该参数时，脚本改测旧监督模式。

默认测试模拟首次安装，没有预先可用的回位目标。添加 `--home` 时，测试使用独立的引导 UUID 创建上一轮启动的临时签名记录，再由服务按正常流程采集本次启动姿态。原客户端请求回位并观察代次和持位确认，测试再从 Mac 接口核对 `return_state=completed` 和模拟设备的 14 个关节角与启动时完全相同。`--home` 和 `--independent` 可组合使用。多次运行需串行执行，共用固定的 8102 端口。

## RealSense 发布进程

下列工具仅用于旧版独立采集。新版 `g1_server` 和 Vision Pro 不启动也不订阅它。

`tools/teleimager.cpp` 是独立的 G1 头部 RealSense 发布器。使用 CMake 选项 `G1_WITH_REALSENSE=ON` 并提供 librealsense2、libturbojpeg、ZeroMQ 开发包即可构建 `g1_teleimager`。共用一个 848×480、30 fps 采集管线。彩色输出是单段 JPEG，默认绑定 `tcp://127.0.0.1:55555`。深度输出最多 5 Hz，默认绑定 `tcp://127.0.0.1:55556`。部署时需按原设备配置传入 `G1_RGB_BIND`、`G1_DEPTH_BIND`、`G1_REALSENSE_SERIAL`，尤其注意原有深度采集客户端可能订阅有线地址。对应命令行选项为 `--rgb-bind`、`--depth-bind`、`--serial`，`--rgb-only` 可关闭深度采集。

深度使用原始 Z16 和深度相机光学坐标。G1D2 数据包依次为四字节头、小端 uint32 元数据长度、UTF-8 JSON 元数据、紧密排列的小端 Z16、每四个像素采样且深度在 0.15 至 6 米的 float32 XYZ，以及同帧组 JPEG。元数据含内参、畸变、深度到彩色的列主序旋转和米制平移、时间戳与时钟域。无配对彩色帧时输出 G1D1。此进程覆盖项目当前 RealSense 和 ZeroMQ 图传方式，不提供原通用 TeleImager 的可选 WebRTC、GStreamer 和其他相机后端。

`--self-test` 使用内存生成的 8×8 测试帧验证格式，不会打开相机或监听端口。传入 `--fixture` 和临时目录可写出 `fixture.g1d2`。设备驱动、取流及实际标定仍需在目标 PC2 上验证。

在上述回环测试加 `--home --interrupt-home` 可检查回位中停发追踪、取消后持位、拒绝旧请求、重新准备双手以及新回位完成。

用 `--independent --home --head-home` 验证回位请求发出后不再上报手势，单靠本次专用头姿可完成既定回位。追加 `--interrupt-home` 可验证中途停发头姿仍能中止回位，且重新准备后才能发起新请求。
