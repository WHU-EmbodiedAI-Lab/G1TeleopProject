# G1 控制桥 HTTP 接口

[C++ 机载服务](../../robot_cpp/README.md)的 v1 接口提供反馈、双臂启用、急停、服务重启、录制和目标提交。头显跟随与回位优先，机载端按控制状态判断能否接收 API 动作。Vision Pro 的跟随、暂停、回位和维护重启走[头显接口](../../robot_cpp/docs/VISION.md)。

按关节编号调角、控制灵巧手、按距离和转角移动，请使用[手动控制 API](ManualControl.md)。Mac 和 PC2 均可通过 `POST /v1/manual/mode` [直接切换三种模式](ManualControl.md#直接切换模式)，无需遥控器。交接期间也要保活，等目标模式就绪后再发送动作。手动接口与下文的 VLA 双臂目标接口共享控制器，使用独立的模式、角度单位和会话。手动控制期间不能同时启动头显跟随或独立的低层模型任务。在「移动 + 上肢」内可[单独授予或撤销上肢 VLA 控制权](ManualControl.md#移动模式的摆位和-vla-授权)，撤销后继续保活即可保留腰臂持位。

![头显、Mac 和 API 的控制请求](../../robot_cpp/docs/images/control.svg)

## 连接与凭据

服务固定监听 `127.0.0.1:8765`。只使用可信主机上的本地连接或经验证的 SSH 本地端口转发。HTTP 本身未加密。不要将端口绑定到局域网、共享反向代理、容器公开端口或浏览器页面。

首次配置时，如果密钥目录尚不存在，管理员可在 PC2 服务账户下执行以下命令。已有安装应保留凭据目录。命令不会启动控制服务。

```sh
g1_server --init-keys "$HOME/.config/g1-controller"
```

- 每个角色使用独立的 32 字节随机密钥。目录由服务用户拥有，权限 `0700`。两个文件权限为 `0600` 或 `0400`。遇到已有同名文件会失败，不覆盖。机载配置的 `keys` 字段指定密钥目录。
- 监测端使用 `mac.token`，摆位和 VLA 客户端使用 `api.token`。Mac 控制台在需要这些动作功能时还可通过 SSH 请求 API 凭据。通过可信加密通道分别交付，客户端文件仅限各自账户读取。不要把密钥值放入 URL、命令行参数、日志、模型提示词或代码仓库。需要轮换时在新私有目录生成一对新密钥，安排受控停机，更换目录并重启服务后再分发新凭据。
- SSH 授权与 HTTP 权限相互独立。VLA 所用的 SSH 身份应仅能转发到该回环端口，不能读到服务端的 Mac 密钥。避免将有服务端 shell 和配置文件读取权限的账户交给模型进程。

Mac 已自动完成转发。以下转发示例供独立的 VLA 客户端使用，`pc2` 是已配置并核验主机密钥的 SSH 别名。每台客户端可以选不同的本地端口。若已有转发，不需重复开启。

```sh
ssh -N -T -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:18765:127.0.0.1:8765 pc2
```

在 VLA 客户端另一终端，从项目目录读取一次状态。示例只使用 Python 3.8+ 标准库，不跟随重定向，不读取 HTTP 代理设置，不自动重试。

```sh
python3 examples/vla_client.py --port 18765 --token-file "$HOME/.config/g1-vla/api.token"
```

先核对 `simulation` 标记和连接对象。不要仅凭端口号推断是否连接仿真。完整状态由 `VLAClient.status()` 返回，默认配置的 `mac_stop_only` 为 `true`。查询与提交 API 请求均不依赖 Mac。

## 请求与角色

使用 HTTP/1.1。Host 必须是 `127.0.0.1`，可带本地转发端口。认证头是 `Authorization: Bearer <角色密钥>`。GET 无请求体。POST 使用 `Content-Type: application/json`、明确的 `Content-Length` 和 UTF-8 JSON 对象。即使参数为空也要传 `{}`。字段须与下表完全一致。

| 方法与路径 | 权限 | 请求体 | 语义 |
| --- | --- | --- | --- |
| `GET /v1/status` | Mac 或 API | 无 | 读取当前快照，不续约任何控制源 |
| `POST /v1/mac/activate` | Mac | `{}` | 请求首次启用双臂控制器。须具备 `can_activate_arms` 条件，后续检查 `runtime_ready` 和 `hold_confirmed` |
| `POST /v1/mac/resume` | Mac | `runtime_id`、`epoch`、`sample` | 操作员明确确认后，解除当次软件急停并恢复待命 |
| `POST /v1/mac/stop` | Mac | `{}` | 请求停止跟随或回位、尝试双臂持位并拒绝新动作。无需 `epoch` 或监督会话 |
| `POST /v1/mac/service-restart` | Mac | `runtime_id`、`epoch`、`service_restart_ms`、`confirmed: true` | 操作员确认独立支撑与清场后，申请[重启 PC2 服务](#维护重启) |
| `POST /v1/api/target` | API | `{"epoch":E,"sample":S,"seq":N,"q":Q}` | 从当前有效观测提交一组双臂绝对关节角，机载端按[切换条件](#自动切换)受理或拒绝 |
| `/v1/manual/*` | PC2 的 API 角色或 Mac 的独立本机令牌 | 见[手动写入协议](ManualControl.md#写入协议) | 仅手动接口可通过 Mac 回环端口 `18796` 访问。PC2 仍使用 `8765` |

Mac 的常规轮询、触觉刷新和本机采集使用同一个 GET 路径。机载录制使用[资料接口](#机载摆位和资料同步)。急停使用独立 HTTP 会话。默认配置拒绝通过[旧监督接口](#旧版监督接口)切源、复位或重启。凭据和来源校验仍然生效。

## 成功响应与状态

状态查询成功时直接返回状态对象，不额外套一层结果字段。急停回执中 `mode=stopped` 且 `locked=true` 表示服务开始拒绝新动作。实际持位情况要另查 `hold_confirmed`。

| 字段 | 解释 |
| --- | --- |
| `simulation` | 正式 Mac 连接要求此字段为 `false`。合成反馈测试固定为 `true` |
| `epoch`、`sample` | 当前仲裁代次和反馈样本号。尚无有效样本时 sample 可为 0 |
| `mode`、`reason`、`locked` | 机载状态、原因码和停止接收动作标记。默认 `vision` 表示待命或执行头显请求，`api` 表示双臂 API 控制，`manual` 表示手动控制，`stopped` 拒绝新动作。旧监督模式还可出现 `hold` |
| `manual_mode` | 控制器的手动模式，取值为 `off`、`upper`、`mobile` 或 `full`。交接中的目标模式 `pending_mode`、就绪状态 `ready`、各轴权限和实际角度请查 `GET /v1/manual/status` |
| `ready`、`active`、`feedback_age_ms` | 反馈是否新鲜、是否近期成功写入、距最近有效反馈的毫秒数。未知年龄为 null |
| `runtime_ready` | 低层控制器是否已启用。启动待命时为 false，首启可由 Vision Pro 跟随、Mac 启用双臂或低层手动模式发起。原厂步态下的手动控制请检查 `/v1/manual/status` 的 `ready` |
| `mac_stop_only` | 默认 `true`，禁用旧监督接口，允许显式请求启用双臂，启用头显优先的 API 自动切换。字段缺失时不能据此推断服务已升级 |
| `supervision_required` | 默认 `false`。兼容旧监督协议时为 `true`，新版 Mac 始终不发送监督心跳 |
| `vision_independent` | `true` 表示 `mode=vision` 允许头显在 `mac_online=false` 时独立工作。正常启动时默认授权 Vision Pro。字段缺失或为 `false` 时，仍按旧版监督要求处理 |
| `can_release_supervision` | 兼容字段。仅在已有监督、未启动驱动、无外部授权且未锁定时允许释放真机会话 |
| `runtime_id`、`service_restart_ms`、`restart_pending` | 服务实例标识、当前 PC2 单调时钟毫秒票据、重启是否已受理并等待退出。`runtime_id` 与控制代次 `epoch` 独立。`can_restart` 属于旧协议 |
| `tracking_hold`、`tracking_recovery` | 头显追踪等待或失效后已请求持位、正在逐渐恢复速度上限。是否仍在跟随以 `vision_following` 为准，实际持位需另查 `hold_confirmed` |
| `mac_online`、`vision_online`、`vision_following`、`api_online` | 旧 Mac 监督心跳、头显跟踪、头显跟随、有效 API 目标。默认配置下即使 Mac 正在查询，`mac_online` 仍为 `false` |
| `api_available` | 当前能否提交 API 目标。它可在 `mode=vision` 时为真。首条目标还需使用符合条件的新持位样本 |
| `returning`、`return_state` | 本次回位是否仍在执行，以及机载端当前报告的[回位阶段或结果](#回位状态)。原位停稳和移动期间均有 `returning=true`，保留 `mode=vision`，不接收新的跟随或手指目标 |
| `home_available`、`home_custom`、`can_set_home`、`can_pause_home` | 是否有目标、是否来自自定义姿态、能否设置及能否回位。配对头显还要核对[录制状态和保存结果](../../robot_cpp/docs/VISION.md)。这些状态字段不赋予 API 动作权限 |
| `hold_confirmed`、`hold_error_rad` | 持位确认要求反馈有效、近期已提交保持目标、位置接近目标且速度较低。误差为双臂各轴实测位置与持位参考的最大绝对差值，单位 rad，仅在持位且反馈有效时提供。持位确认不能证明机械制动或环境安全 |
| `hold_error_joint`、`hold_error_limit_rad` | 最大位置误差所在关节及持位上限。没有有效持位参考或误差为零时关节名为空 |
| `hold_speed_joint`、`hold_speed_rad_s`、`hold_speed_limit_rad_s` | 持位期间最大速度所在关节、最大绝对速度及阈值。该关节可能与最大误差关节不同 |
| `gravity_scale` | 最近一次成功提交的命令中用于实时重算重力的比例，未激活时为空。此值不代表力矩传感器读数 |
| `can_resume` | PC2 当前允许恢复待命。头显还须核对完整心跳的 `CAN_RESUME` |
| `mac_resume_supported` | PC2 提供 Mac 软件急停解除接口。缺失时，Mac 不尝试调用旧的监督复位接口 |
| `can_reset`、`can_select_vision`、`can_select_api` | 旧监督协议的可用性提示，默认配置下均为 `false` |
| `q`、`dq` | 14 维实测双臂位置和速度，单位 rad 和 rad/s |
| `joints`、`rpy`、`battery` | 29 维全身关节角、3 维惯导欧拉角、0 至 100 的电量百分比。角度为 rad |

不可用的传感数据为 `null`。不要用零向量补值。客户端应允许增加其他诊断字段。

### 回位状态

新版 `GET /v1/status` 的 `return_state` 对应 8099 完整心跳中的 `hb.RETURN_STATE`。这是当前状态，控制源改变、锁定或新动作均可改变结果。旧机载端可能不返回该字段。API 客户端只能查看，不能请求回位。

| 值 | 含义 |
| --- | --- |
| `idle` | 没有正在进行的回位或可报告的结果。单独看到此值不能推断已经到位 |
| `settling` | 已停止跟随，先保持当前参考，等待双臂连续稳定 0.12 秒 |
| `moving` | 正在执行回位轨迹，包含到达终点后等待停稳的时间 |
| `completed` | 已达到目标姿态并停稳。当前是否确认持位仍看 `hold_confirmed` |
| `unsettled` | 受理后 0.7 秒内未能停稳，已中止回位并请求持位 |
| `rejected` | 当前跟随代次的回位请求未满足条件，机载端已改为原位暂停 |
| `cancelled` | 头显在回位中请求原位暂停，回位已取消 |

稳定判据和短暂持位条件见[机载回位逻辑](../../robot_cpp/docs/MOTION.md)。出现锁定时，优先检查 `locked`、`mode` 和 `reason`。

### 急停与失联

Mac 发出急停后，若未确认结果，会先回读状态再决定是否重试。检测到服务更换时会停止向新进程重发。机载端收到请求后使旧代次失效，停止跟随或回位并撤销当前 API 目标。Mac 急停原因为 `mac_stop`，头显急停原因为 `vision_stop_emergency`。如已处于维护或故障停机，仍保留原始原因。双臂尚未启用时，急停不会开启写入。已启用时，机载端尝试在最近有效实测姿态持位。请现场核实实际状态。

检查现场并排除急停原因。机载录制、保存和转换结束后，在 Mac 右上角点「解除急停」并确认，或在头显点[「恢复待命」](../../G1TeleopAVP/README.md#头显与-mac-急停后)。Mac 使用独立的 Mac 凭据提交当前实例、急停代次和该代次内最近 700 毫秒的反馈样本。重复急停使旧确认失效。服务拒绝过期请求，客户端不自动重试。成功后 `mode=vision`、`reason=mac_resume` 或 `vision_resume`，更新 `epoch`，保持 `vision_following=false`。继续跟随须重新准备双手并手动开始。API 需要恢复待命后的全新观测。维护和故障停机需现场处理。

独立跟随期间，Mac 接入或退出不会停止跟随。每个有效手帧最多推进一次目标。过期帧和部分写入超时按[机载规则](../../robot_cpp/docs/MOTION.md#追踪有效性与写入边界)处理。追踪明确失效或追踪数据达到 250 ms 有效期时，废弃旧动作，须重新准备双手并手动开始。配套 C++ 服务在回位时单独校验头姿，失去有效追踪后取消本次回位。

软件急停依赖网络、控制进程和驱动。请求超时或连接中断时，机载端可能已接收请求，但 Mac 尚未收到回执。此时无法从本机判断机器人已停，请使用现场独立保护。断开或退出会终止重试，重新连接不会自动恢复动作。

### 维护重启

Mac 使用 `mac.token` 向 `POST /v1/mac/service-restart` 发送一次请求。头显使用 [8099 接口](../../robot_cpp/docs/VISION.md)。重启会停止运动和机载录制，中断持位与图传。确认整机、双臂有独立支撑且周围人员已撤离后才可提交。各控制模式、急停、故障、录制和反馈未就绪时均可请求重启。

```json
{"runtime_id":1234,"epoch":7,"service_restart_ms":5849321,"confirmed":true}
```

确认只适用于当前真机连接、`runtime_id` 和 `epoch`，30 秒后失效。提交时使用最近 0.9 秒内状态的正整数 `service_restart_ms`，不使用本地时钟或关节样本，不依赖 `ready` 或 `can_restart`。旧服务缺少票据时请更新 PC2 服务。新版服务未发出票据时请检查托管配置。

返回快照的 `restart_pending=true` 仅表示已受理。Mac 继续轮询，即使回执丢失也不自动重试。需观察到 `runtime_id` 变化、`mode=stopped`、`locked=true`、`restart_pending=false`，并核对控制器未激活、没有启用请求、跟随、回位、移动或 API 动作。新进程默认保留软件急停或进入软件急停，维护锁与故障锁继续生效。原动作不会自动恢复。60 秒仍未确认时请保持现场保护并核查 PC2。

## 自动切换

默认配置下，VLA 模型和其他 API 调用方共享双臂目标入口。服务依据当前机载状态决定是否接受目标。头显完整心跳中的 `AUTO_API=true` 表示支持这一流程。是否可以发下一条目标以 `GET /v1/status` 返回的 `api_available` 为准。服务收到请求时会再次核对条件。

| 情况 | 机载行为 |
| --- | --- |
| 冷启动、双臂未启用或初始化未完成 | 可读状态，拒绝模型动作。头显跟随、Mac 启用双臂或低层手动模式可首次启用控制器 |
| `mode=manual` | 拒绝模型动作和新的头显跟随请求。须先结束手动控制，并依据最新状态重新判断能否接管 |
| 头显跟随或回位中 | 拒绝 API 目标，不排队。短时缺帧若仍在跟随，也不能接管 |
| `mode=vision` 且头显未跟随或回位 | 等待有效反馈、已启用的控制器和确认持位。首个通过校验的目标将 `mode` 改为 `api` 并更新 `epoch` |
| `mode=api` 且目标仍有效 | 可按新样本继续提交。连接头显或准备双手不改变来源 |
| 头显主动「开始跟随」并获机载确认 | 服务立即废弃当前 API 目标并更新 `epoch`。旧代次请求失效 |
| API 目标到期 | 请求持位，回到 `mode=vision` 待命，更新 `epoch`。不自动开始跟随 |
| 急停、故障或维护停机 | 拒绝所有新动作。普通软件急停可由 Mac 解除或在头显[恢复待命](../../G1TeleopAVP/README.md#头显与-mac-急停后)，之后仍需全新观测 |

### 目标与时效

1. 取得新状态。首条目标要求 `mode=vision`、`runtime_ready=true`、`active=true`、`ready=true`、`hold_confirmed=true` 和 `api_available=true`。使用持位确认后的新样本推理。仅查询状态不会接管控制，也不会延长目标寿命。
2. 以原观测的 `epoch`（E）和 `sample`（S）、递增的 `seq`（N）及关节角数组 `q`（Q）提交目标。E、S、N 必须为 1 到 2⁵³−1 的 JSON 整数。Q 为 14 个有限数值，单位为弧度，先左臂七轴，再右臂七轴。每侧依次为肩俯仰、肩滚转、肩偏航、肘、腕滚转、腕俯仰、腕偏航。v1 不包含手指、腰部或腿。不能直接提交 GR00T 的左右交错 26 维向量。
3. 首条目标获准后，使用返回状态中的新代次，后续推理读取该代次的新样本，`seq` 和 `sample` 均继续递增。每个样本只能用一次。若 `api_online=true` 且 `api_available=true`，可在目标仍有效时继续提交，不要求每帧都重新持位。
4. 服务接收时样本年龄须小于 200 ms。目标从**原始观测时刻**起最多有效 250 ms。换源、暂停、急停或目标超时后丢弃旧结果。再次接管须从新的可用持位样本重新开始。不要把旧结果套上新代次、时间戳或采样号重发。

机载端检查关节范围、目标与原样本和最新反馈的逐轴差值。每轴差值上限为 0.12 rad，输出变化率上限为 0.35 rad/s。接受目标不能证明已执行、到位或具有物理净空。软件不提供碰撞检测、桌面约束、人员检测或动态平衡验证。

[Python 示例](../examples/vla_client.py)提供 `VLAClient.status()` 与 `VLAClient.submit(observed, seq, q)`，后者只提交调用者提供的一次目标。C++ 的 [N1.7 专用接口](../../robot_cpp/docs/N17.md)单独使用 `/v2/n17/target`。该入口默认关闭，须同时启用 `n17_enabled` 和 `n17_targets`，同样遵守头显优先规则。

## 旧版监督接口

**以下接口只适用于明确启用[旧版兼容配置](../../robot_cpp/docs/MAC.md#旧版兼容)的部署。** 当前 Mac 控制台没有这些操作，也不维护旧会话。默认服务会拒绝下列请求。

| 方法与路径 | 权限 | 请求体 | 语义 |
| --- | --- | --- | --- |
| `POST /v1/mac/supervise` | Mac | `{"epoch":E,"supervisor":C}` | 旧版控制台申请监督。拒绝抢占，不解锁或切换来源 |
| `POST /v1/mac/heartbeat` | 当前监督端 | `{"supervisor":C}` | 仅续约本次监督，不能创建或恢复会话 |
| `POST /v1/mac/release` | 当前监督端 | `{"epoch":E,"supervisor":C}` | 兼容接口。仅在 `can_release_supervision` 为真时释放会话，正式控制台不提供此开关 |
| `POST /v1/mac/reset` | 当前监督端 | `{"epoch":E,"supervisor":C}` | 仅在 `can_reset` 时回到 hold，须重新选择控制源 |
| `POST /v1/mac/restart` | 当前监督端 | `{"epoch":E,"supervisor":C}` | 仅在 `can_restart=true` 时申请[待命服务重启](../../robot_cpp/docs/VISION.md)，API 无权请求 |
| `POST /v1/mac/mode` | 当前监督端 | `{"epoch":E,"mode":M,"supervisor":C}` | M 为 `"hold"`、`"vision"` 或 `"api"` |

C 为本次监督会话的标识，由旧版控制台在连接时随机生成，格式为 32 个小写十六进制字符的 JSON 字符串。每次申请使用新值，只保存在内存中。服务端不在状态、日志或错误响应中返回该值。它与 HTTP 角色凭据配合使用。`vision_independent=true` 且 `mode=vision` 时，新建监督会话不改变 `epoch`，避免打断头显操作。其他模式下获取监督及获准释放监督会更新 `epoch`。失效的会话标识不能续约。

这里的 E 为当前代次，M 是旧模式名。旧版监督模式中，`POST /v1/api/target` 需事先有有效的 Mac 监督会话和 API 授权。首条目标须在 `mode=api`、持位已确认且控制器就绪时提交。格式和时效同[上述 v1 规则](#目标与时效)。头显在旧模式下不能抢占 API。

### 监督与失联

旧版监督端申请会话后建议每 250 ms 发送一次心跳。仅当前监督端的心跳能续约。`mac_online=true` 表示存在有效监督会话。独立遥操兼容模式下，仅 `mode=api` 会因 Mac 心跳中断 1.2 秒而停机。API 目标过期后仍保留授权，持续监督要求不变。若旧机载端未声明独立遥操能力，Mac 心跳超时也可能中止头显跟随。

## 错误响应

可解析的拒绝响应为 `{"error":"原因码"}`，不回显请求正文或凭据。

| HTTP 状态 | 典型原因 | 处理 |
| --- | --- | --- |
| 400、411、413、415、431 | 格式、字段、长度或数值非法 | 修正客户端，重新读取状态。非法目标可能使当前 API 动作失效并请求持位 |
| 403 | `mac_stop_only` | 机载配置拒绝旧版 Mac 监督或管理请求。请停止发送该请求 |
| 401、403 | 凭据错误或角色无权调用 | 核对密钥与权限，勿打印密钥 |
| 404、405 | 未知路径或方法不匹配 | 按接口表检查请求 |
| 409 | `supervision_busy`、`not_supervisor`、`release_unavailable` | 分别表示已有监督端、当前会话无效、当前不能释放监督。拒绝后不自动重试或抢占 |
| 409 | `restart_unavailable`、`restart_pending` | 当前条件不允许或已在重启。核对实例标识和机载状态，不重复申请 |
| 409 | `stale_epoch`、`stale_sample`、`replay`、`locked`、`mode_unavailable`、`api_unavailable`、`target_too_far` 等 | 放弃该请求和旧预测，重新读取状态，不自动切换模式 |
| 408、5xx、断连 | 超时、服务故障或关闭 | 结果可能未知，由操作员复核 |

## Vision Pro 电量

Mac 鉴权的状态响应附带 `vision_battery`（0–100）、`vision_power_state`（charging、unplugged、full、unknown）和 `vision_power_age_ms`。缺失或至少 3 秒没有更新时返回空值。0% 是有效读数。API 角色无此附加信息。电量上报本身不续约 Mac 心跳、手部跟踪、API 授权或控制代次。

## 机载摆位和资料同步

API 角色向 `/v1/api/move` 提交本次 `epoch`、新鲜的 `sample` 和 `preset`。选 `model` 为双臂对称前伸并复位双手，选 `sides` 为垂臂。预设与显式 `q` 互斥。低层摆位中或反馈中断使 `model_reset_pending` 为真时，不能提交低层模型动作。反馈有效但摆位结束仍未到位时，PC2 返回 `reason=api_pose_warning`、`model_pose_warning=true` 和 `model_reset_pending=false`。这是警告，仍需正常满足持位和首步检查。移动模式的分通道警告见[手动控制](ManualControl.md#移动模式的摆位和-vla-授权)。

Mac 角色通过 `POST /v1/mac/record/start` 和 `stop` 提交当前 `runtime_id`。机载状态的 `recorder` 给出录制、写盘、缓存时长、采样及三路帧数。

`POST /v1/mac/record/live` 仅提交 `runtime_id`。PC2 异步保存请求前最多 30 秒的缓存，保留当前录制和控制状态。收到成功回执后，在 `recorder` 中核对 `live_flushing=false`、`live_error` 为空和 `last_live_id` 已更新。写入繁忙或无可用缓存时返回 `409 live_unavailable`。

`POST /v1/mac/record/list` 接收从 0 起的 `page`，仅返回已保存录制的清单。用户点「下载所选」后，Mac 才对所选记录调用 `POST /v1/mac/record/read`，提交 `id`、`file` 与 `offset`。下载独立于急停连接。中断后再次选择同一记录并发起下载，可按文件游标续传。

## 本机采集栏与手部反馈

Mac 录制时以约 30 Hz 为目标查询 `GET /v1/status`。采集栏显示时会复用已有状态和录制读数，需要更新触觉时补充只读查询。Mac 角色的状态响应包含可选的手指电机、指尖触觉、原始通道及样本年龄，详见[手部字段](Tactile.md)。低字节仅置位 0x04 时，Mac 可读取 `touch_timeout_left` 和 `touch_timeout_right` 诊断数组，正常数据中相应位置为空。没有传感器时字段为空或省略。VLA 角色不接收这组附加数据。前向 USB 广角画面经独立的 [8102 图传](Cameras.md)接收。
