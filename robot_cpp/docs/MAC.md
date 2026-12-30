# Mac 监测和急停

G1Controller 可查看机器人状态、控制录制、启用双臂和请求急停。常规遥操由 Vision Pro 独立完成。Mac 客户端在用户点「连接」后使用 SSH 隧道访问 PC2 的 `127.0.0.1:8765`。C++ 服务只在 IPv4 回环监听。无需在局域网开放 8765。

## PC2 上应保留的内容

- 继续使用原客户端配置的 `unitree` SSH 账户、主机密钥和端口转发。Swift 的 `RobotTunnel.swift` 通过 SSH 执行内嵌的 `python3 -I -S -c`，从 `~/.config/g1-controller/mac.token` 读取凭据。C++ 服务进程无需 Python 解释器，但 Mac 通过 SSH 读取凭据时仍会用到 PC2 的系统 `python3`。
- 让服务配置 `keys` 指向同一目录。目录归运行服务的账户所有，权限为 `0700`。`mac.token` 和 `api.token` 必须不同，均为同一账户所有的普通文件、单链接，权限为 `0400` 或 `0600`。迁移时沿用原文件。单独保留跨开机的自定义回位文件 `arm-home-custom.json`。同时保留 `arm-home.json` 和 `operator-review.lock`，前者与开机标识和 Mac 密钥关联，后者保留需要人工复核的锁定状态。
- Mac 通过同一条 SSH 连接读取 `peers.json` 中的 `G1_VISION_IP`，并调用 `/usr/bin/ss` 统计该头显在 8012 和 8102 上的 TCP 字节数。该文件适用相同的私有文件要求，大小最多 1024 字节。应与服务实际采用的地址一致。API 流量另由 8765 响应头提供。
- 8102 提供前向和双腕预览，沿用原叶证书、配对令牌和私钥。头显、USB 视频和 8099 状态接口见 [Vision Pro 说明](VISION.md)。早期采集端 8090、8091 为[独立可选服务](../legacy/README.md)，当前 Mac 客户端无需启动它。
- 需要手部触觉数据显示时，让 `tactile_dir` 指向原触觉进程写入的目录。C++ 服务读取 `left.touch.json`、`right.touch.json`，保留两侧的数值、原始计数、状态、超时标志和采样年龄。没有新鲜有效样本时不填充虚构数值。

![控制和急停流程](images/control.svg)

## 控制桥

请求使用 HTTP/1.1、Bearer 和 JSON。下表列出主要接口。服务器的默认配置为 `mac_stop_only=true`、`vision_independent=true`。

| 路径 | 方法与角色 | 请求 |
| --- | --- | --- |
| `/v1/status` | GET，Mac 或 API | 无请求体，按角色返回状态 |
| `/v1/mac/resume` | POST，Mac | 提交 `runtime_id`、`epoch` 和 `sample`，只解除当次普通软件急停 |
| `/v1/mac/stop` | POST，Mac | 空 JSON 对象 `{}`，客户端使用单独的优先会话，无需申请监督 |
| `/v1/mac/activate` | POST，Mac | 空 JSON 对象 `{}`，请求一次性启用双臂控制器，替代头显首次跟随 |
| `/v1/mac/service-restart` | POST，Mac | `runtime_id`、`epoch`、`service_restart_ms`、`confirmed=true`，详见[服务重启](../../G1Controller/docs/API.md#维护重启) |
| `/v1/mac/record/{start,stop,list,read}` | POST，Mac | 控制或读取[机载录制](EPISODES.md) |

- **查看状态。** 状态中 `mac_stop_only=true`、`supervision_required=false`。字段 `mac_online=false` 表示没有旧式监督心跳。Mac 的连接情况以客户端实际收到的状态为准。查询不会改变跟随代次，Mac 断开不会触发监督超时。
- **急停。** 在 Mac 点「急停并保持」或在应用前台 0.5 秒内连按两次空格。急停使当前动作失效，机载端尝试保持双臂并拒绝新动作。正常受理时 `mode=stopped`、`locked=true`、`reason=mac_stop`。已有故障时保留原停止原因。实际持位另看 `hold_confirmed`。断开和重连不会自动恢复动作。
- **启用双臂。** `can_activate_arms=true` 时（服务重启、首次开机或双臂尚未初始化），Mac 可发一次 `POST /v1/mac/activate` 请求启用双臂控制器。状态中 `activation_pending=true` 表示已受理，`runtime_ready=true` 表示初始化完成。启用后双臂持位，不发送任何动作；随后 API 或头显按交接规则接管。急停、故障或头显正在跟随/回位时拒绝该请求。头显「开始跟随」仍可正常接管，此请求不取代头显控制权。
- **恢复待命。** `can_resume` 表示机载端是否允许恢复本次软件急停（Mac 的 `mac_stop` 或头显的 `vision_stop_emergency`）。双臂未启动或持位已确认且机载条件满足时，由现场操作员在支持 `mac_resume_supported` 的 Mac 连接中点「解除急停」，或在[头显](VISION.md)点「恢复待命」。成功后状态变为 `mode=vision`、`reason=mac_resume` 或 `vision_resume`，代次更新。正常换版停服时，未解除的软件急停通过私有目录下的 `software-stop.lock` 保留，恢复时不会重放在途目标。需要重新准备双手并手动开始跟随。此操作不能解除维护或故障停止。
- **拒绝旧操作。** 旧 Mac 客户端即使持有有效凭据，申请监督、发送心跳、释放监督、切换模式、复位或重启都会收到 403。这些限制只针对旧的 Mac 操作。头显和 API 按以下规则交接。

正常响应为 200。服务在 Mac 成功响应中附加 `X-G1-Api-Traffic`，依次为实例标识、累计接收字节、累计发送字节和请求次数，逗号分隔。客户端根据状态查询计算增量。认证或角色错误返回 401 或 403，冲突可返回带 `error` 字段的 409，例如 `stale_epoch`。

连接上限为 16。读取请求限时 1 秒，发送响应限时 0.5 秒。请求头和 v1 请求体各限 8 KiB。v1 响应至多 64 KiB。N1.7 预测和目标请求体各限 64 KiB，观察响应至多 8 MiB。

## 头显与 API 交接

API 使用独立凭据。机载端自动决定能否接收目标，默认无需 Mac 在线。`api_available` 表示当前能否提交新目标，`api_online` 表示已有生效的 API 目标。头显收到的 `AUTO_API=true` 表示服务支持自动交接。

1. **冷待命。** 首次启用双臂可由头显手动发起跟随，或由 Mac 控制台请求一次性启用（见上）。API 不能启动双臂。头显跟随、回位、急停或故障期间，服务拒绝新目标，不缓存等待执行。
2. **首个目标。** 双臂已启动、运行就绪、反馈有效且已确认持位时，API 从 `GET /v1/status` 读取 `mode=vision`、`api_available=true` 和持位后的新观测。用这次观测的 `epoch`、`sample` 和递增的正整数 `seq`，连同左七右七的弧度目标 `q` 提交 `POST /v1/api/target`。首个有效目标使服务进入 `mode=api`，响应中返回新 `epoch`。后续请求须使用新代次、更新的样本和递增的 `seq`。
3. **目标过期。** 服务只接受不足 200 毫秒的观测，目标从原始采样时刻起最多有效 250 毫秒。目标过期时，服务请求持位、回到头显待命并更新代次。再次接手须从新观测重新计算，不能给旧目标改样本号重发。
4. **头显接手。** 连接头显、准备双手和上报追踪不会抢占 API。操作员点「开始跟随」且机载端受理后，原 API 目标和旧代次失效。头显再次暂停后，要等待新的持位确认和观测。

[GR00T N1.7](N17.md) 的预测诊断不参与控制。另行启用的 `POST /v2/n17/target` 与双臂 API 共用交接规则。两种动作入口都不能解除急停。

## 旧版兼容

仅在机载配置显式设置 `mac_stop_only=false` 时可用。旧客户端可用 32 位小写十六进制 `supervisor` 标识监督会话。若还需头显依赖旧版 Mac 监督，须同时配置 `vision_independent=false`。Mac 1.4.1 不会发出以下请求，无法为旧模式提供监督心跳。

| 旧接口 | 方法与角色 | 请求字段 |
| --- | --- | --- |
| `/v1/mac/supervise`、`/v1/mac/release` | POST，Mac | `epoch`、`supervisor` |
| `/v1/mac/heartbeat` | POST，Mac | `supervisor` |
| `/v1/mac/mode` | POST，Mac | `epoch`、`supervisor`、`mode` |
| `/v1/mac/reset`、`/v1/mac/restart` | POST，Mac | `epoch`、`supervisor` |

旧监督模式下不自动交接。API 需先获得旧客户端的明确授权，并持续接受监督。API 模式或 `vision_independent=false` 时，已有监督会话的心跳中断 1.2 秒会触发 `mac_timeout`。只读查询不会续期。

## 与 Swift 客户端互测

在 macOS `robot_cpp/` 目录执行。需要 Swift 编译器、Python 3、openssl 命令行和已构建的 `g1_fixture`。`MAC` 指向含 `Sources/G1Controller` 的 Mac 项目，`BUILD` 为 CMake 构建目录，`G1_ASSETS` 是机器人资产根目录，`LAB` 含已有的 `G1Cola/live01/state.json` 和 `G1Cola/live01/front.jpg`。

```bash
python3 -B tests/mac_network.py --mac "$MAC" --build "$BUILD" \
  --assets "$G1_ASSETS" --lab-root "$LAB"
```

脚本直接编译 `Transport.swift`、`ControlStatus.swift`、`TrafficMeter.swift`、`CameraTransport.swift` 和测试入口。测试服务在临时目录生成独立凭据与证书，全部连接只使用本机回环和临时端口。使用 1.4.0 源码时，脚本检查独立待命、反馈数据、两类凭据、旧请求拒绝、查询不改变跟随代次、优先急停、重连后仍处于停止状态和 API 双向字节统计。使用旧版客户端源码时改测旧监督模式。

测试使用内存设备，结束时断言设备写入及模型动作评估均为零。它没有登录真实 PC2、启动 Mac 图形界面或调用实机 DDS。SSH 身份验证、无线传输、USB 摄像头配对、systemd 实际重启以及硬件时序仍应在目标环境单独验收。
