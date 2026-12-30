# 原始记录与 LeRobot v2.1 导出

![手动录制与急停片段](images/recording.svg)

## 机载录制与急停保存

PC2 启动后，在待命、持位、头显跟随和 API 模式下都保留最近 30 秒的数据。传感器按 30 Hz 采样，三个 USB 采集线程分别提交完整的 MJPEG 帧。概览和 Vision Pro 共用同一个手动录制会话。预览帧率、画质和标定不改变原始录制。Mac 的旧本机采集栏独立工作。

[EpisodeWriter](../include/g1/episode.hpp) 在内存中按单调时间排序。环形缓存上限为 1.5 GiB，手动与滚动写入队列各有 96 MiB 上限。超过容量时记录丢失计数。服务刚启动时只能保留已采集的时长。Mac 或头显发出软件急停时，先撤销运动，再按停止时刻冻结最近一段，由后台线程写入 `emergency_<UUID>`。同一代次的重试不会重复保存。断电、硬件断路及网络断开不等同于服务收到急停请求。

Mac 上的「30sLive保存」将请求前最多 30 秒的缓存另存到 `live_<UUID>`。这类片段使用 `kind=live` 和 `source=mac_live`，与急停片段共用采集数据，使用独立的后台写入线程，不中断普通录制。

手动录制写入 `episode_NNNN`，并保留供旧导出工具使用的同步索引 `data.json`。三类资料均有以下文件。

- `sensors.jsonl` 保存全部 29 轴、IMU、两手 12 个电机、触觉原始包与状态、动作和采样时间。重复的传感器时间戳表示同一份反馈。
- `images.jsonl` 按真实时间索引每路独立编号的 `colors/NNNNNN_color_K.jpg`。K 为 0、1、2 时依次对应头部、左手腕、右手腕。
- `ready.json` 在写入关闭后原子发布，给出来源、类型、帧数、缺失和丢弃统计。`referenceOnly` 表示有原始包但该指的力值无效。保持原始数据，不能将它当作正常力或零值。

排查手臂抖动时，可对齐 `sensors.jsonl` 的 `action_source`、`actions` 和 `telemetry`。有有效发布指令时，`telemetry.commandGravityScale` 记录重力补偿比例，`telemetry.commandArmEffort` 记录双臂前馈力矩（左 7 轴、右 7 轴，单位 N·m）。`telemetry.tauEst` 来自 29 轴电机反馈。旧版录制和没有有效指令的采样会缺少这两个指令字段，缺失值不能当作零。

Mac 在「录制资料库 → 机器人」中显示 PC2 已保存的会话。普通录制与急停片段均需勾选后点「下载所选」，支持多选。下载中断后，再次选择并发起下载即可续传。详见[下载机载录制](../../G1Controller/docs/Library.md#下载机载录制)。视频和关节记录保存在仓库之外，请关注两端存储空间。

### 停止与恢复

`start(task)` 和 `stop()` 均为异步请求。停止后等待 `status()` 的 `recording` 和 `flushing` 都变为 `false`，再检查本次结果。下一次成功接受 `start()` 时，错误和计数清零并分配新目录，已有文件会保留。

| 结束状态 | 文件与处理 |
| --- | --- |
| `error == "episode_empty"` | 写入 0 帧，仅保留 `data.json.partial`，跳过转换。检查前向画面及双手反馈，恢复有效跟随后重新录制。 |
| `error == "episode_write_failed"` | 写入、图像头解析或尺寸一致性检查失败。即使 `frames` 大于 0，也不会发布 `data.json`。检查存储和输入图像，跳过转换。 |
| `error == ""` 且 `1 ≤ frames < 10` | 原始记录已保存，帧数不足以导出 LeRobot。 |
| `error == ""` 且 `frames ≥ 10` | 可以尝试转换。检查 `dropped`，并确认导出器过滤后至少剩 10 条有效样本。 |

旧版曾在本机模拟复现前视预览有图、独立头部源离线时仍生成零帧 `data.json` 的问题。新录制改用前视源，且零帧不会生成完整索引。旧目录中的空记录不会自动删除。导出器未找到可转换记录时也可能正常退出，需要核对 `meta/source_map.json` 中是否出现本次目录名。

## 离线转换

[g1_lerobot](../tools/convert_to_lerobot.cpp) 作为单独的 C++ 程序运行，依赖 Apache Arrow C++、Parquet C++ 和带 libx264 的 FFmpeg。CMake 打开 `G1_WITH_LEROBOT` 可构建。JSON 转换和 Parquet 写入均在 C++ 完成，FFmpeg 使用独立的进程。可通过 `--ffmpeg` 指定可执行文件。

```sh
cmake -S . -B build -DG1_WITH_LEROBOT=ON
cmake --build build --target g1_lerobot episode_test
./build/g1_lerobot --raw /data/raw/task --out /data/lerobot/task --fps 30 --task "pick up the bottle" --dry-run
./build/g1_lerobot --raw /data/raw/task --out /data/lerobot/task --fps 30 --task "pick up the bottle"
```

- 选择名字含 `head` 的相机，否则优先 `color_0`。未完成、图像缺失、字段不完整、非有限数值的记录或帧会跳过。至少需要 10 帧。仅在需要复核旧脚本缺值补零行为时显式使用 `--legacy-zero-fill`，补零不能代替真实反馈。
- 逐帧读取 `states` 和 `actions` 里的 `qpos`。41 维依次为腿腰 15、左臂 7、右臂 7、左手 6、右手 6。保留原始单位。该存档布局与 [Stage C 的 26 维观测](N17.md) 分开使用。不要将完整 41 维向量直接提交给模型。
- 每 1,000 条 episode 建立一个分块。输出八列 Parquet、H.264 / yuv420p 视频和五个元数据文件。时间戳由帧号与指定帧率推算，不能用它判断实际相机曝光或通信延迟。保留原始文件以供回查掉帧。
- 增量转换依据 `meta/source_map.json` 中的目录名跳过旧数据。要求任务、机型、图像尺寸与帧率保持一致。`--force` 允许覆盖已登记的同长度记录，沿用编号与全局索引。帧数发生变化时请改用新目录。写入期间不要同时训练或读取该数据集。多文件更新并非单个原子事务，意外中断后需检查一致性。
- 测试用 `--dry-run` 仅统计将要转换的帧，不生成数据集。默认 `--robot-type` 为 `unitree_g1_brainco_revo2`。

## 核对

`episode_test` 检查队列、连续录制、关闭排空、异常图像、无帧停止、全部帧被拒、空录制时退出和失败后重新录制。可使用 NumPy、OpenCV、PyArrow 运行完整文件核对。加 `--legacy` 时还会比对原 Python 导出的所有元数据字段和 Parquet 值。

```sh
python3 -B tests/lerobot_parity.py ./build/episode_test ./build/g1_lerobot \
  --ffmpeg /path/to/ffmpeg --legacy /path/to/convert_to_lerobot.py
```

本地用两条合成记录检查了 22 帧视频解码、41 维数据、连续索引、结束标记、空跑、增量跳过、强制重新转换和未完成记录跳过。所有五份元数据和两份 Parquet 内的数值与原脚本一致。原脚本本次使用其 OpenCV 视频回退路径。新导出器的 FFmpeg 编码结果按解码帧数和尺寸核对，未要求编码字节相同。
