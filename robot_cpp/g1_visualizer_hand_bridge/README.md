# BrainCo 灵巧手串口桥

`g1_brainco_visualizer` 占用左右手串口，通过 DDS 接收目标并发布手指电机反馈。配置触觉采样后，桥接进程把原始数据写入运行目录，供 PC2 读取。[Mac 触觉说明](../../G1Controller/docs/Tactile.md)列出了读数有效性与异常标记。

![双臂控制、手部串口桥和 Mac 反馈在 PC2 系统中的位置](../docs/images/system.svg)

## 构建依赖

头文件默认取自同级的 [brainco_hand_service](../brainco_hand_service/)。厂商动态库需自行提供，路径为 `lib/<架构>/libbc_stark_sdk.so`。已有安装可用 `-DBRAINCO_SOURCE=/home/unitree/brainco_hand_service` 指向包含 `include` 和 `lib` 的目录。还需要 Unitree SDK2、Cyclone DDS、Boost.Program_options、yaml-cpp 和 fmt。

在 `robot_cpp` 中构建串口桥。

```sh
cmake -S g1_visualizer_hand_bridge -B g1_visualizer_hand_bridge/build -DCMAKE_BUILD_TYPE=Release
cmake --build g1_visualizer_hand_bridge/build -j 2
```

## 部署边界

### 单指故障隔离

更新时先部署手部驱动，再部署控制服务。两侧手部状态均在 `reserve[0]` 发布能力标记 `0x47314631`。手动控制状态中的 `finger_stop_supported=true` 表示驱动和反馈均已就绪。

当某一路收到 `mode=0x53` 且 `dq=-1` 的专用停止标记时，驱动向该轴发送单轴零速度指令，改用独立位置指令控制同手其余轴。普通位置包、超时及退出持位不会把错误的编码器位置回写到故障轴。该轴 `reserve[1]=1` 表示已调用停止接口，物理停转仍需现场确认。驱动重启前持续保留隔离。排故后需在未接管且有独立支撑的情况下重启手部驱动和 PC2 控制服务。

### 服务路径

[systemd 示例](../deploy/g1-brainco-visualizer.service) 沿用 PC2 上的独立安装目录和 `br0` 网卡。安装前按实际路径核对 `WorkingDirectory`、`ExecStart`、`LD_LIBRARY_PATH`、DDS 网卡及串口权限。旧的 `install-service.sh` 使用固定路径和 `eth0`，会直接重启服务。不可同时运行串口桥和厂商的 `brainco_hand_server`。
