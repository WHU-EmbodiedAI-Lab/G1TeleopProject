# Vision Pro 前向广角配对

[PC2 的 C++ 服务](../../../robot_cpp/README.md)采集头部广角和左右手腕三路图像。Vision Pro 只订阅前向广角。Mac 可以[分别校正和预览三路画面](../../../G1Controller/docs/Cameras.md)。关闭头显预览不影响机载录制。

![三路采集、预览、手动录制和急停保存的关系](../../../robot_cpp/docs/images/recording.svg)

## 部署与配对

在 PC2 上按[机载配置说明](../../../robot_cpp/README.md#配置与迁移)配置 `usb_dir`。目录应已包含 `cert.pem`、`key.pem`、`token`。头显要求配对令牌为 64 位小写十六进制文本。

在 Mac 上核验目标 SSH 主机指纹后，从 `G1TeleopAVP/` 运行以下命令。使用其他地址时，调整 `PC2`。

```sh
PC2=unitree@192.168.123.164 bash robot/usb_cameras/pair.sh
```

[pair.sh](pair.sh) 通过已验证的 SSH 读取 PC2 默认目录 `~/.config/g1-usb-cameras` 的令牌和 TLS 叶证书 SHA-256 指纹。若 `usb_dir` 自定义，请先把脚本内的远端目录改为对应路径。私钥留在 PC2，脚本不安装或重启任何服务。

Mac 上的 `build-device/usb-cameras.xcconfig` 会更新。[Cameras.xcconfig](../../Cameras.xcconfig) 仅为头显真机构建载入这些凭据。重新构建、签名并安装应用，进入沉浸空间后打开「前向广角」。Mac 也可通过「导入配对文件…」选择该文件。令牌或证书更换后须重新配对。请勿提交配对文件或分发含有凭据的应用包。

## 帧率与画质

头显默认请求 `/v1/camera/front?fps=30&quality=auto`，通过 WSS 8102 接收 JPEG。客户端解码交付后逐帧回复 `ack`。头显预览可选 10、30 或 60 fps，[画质与带宽设置](../../README.md#图传帧率和画质)不影响机载原始图像。

## 验证

在 Mac 的 `G1TeleopAVP/` 目录运行探针，读取前向视频并报告尺寸、实收帧率、首帧时延及最大间隔。该工具临时占用一个预览连接，不保存图像。示例采样 10 秒，可在最后追加 `60 smooth`。

```sh
xcrun swiftc -O G1Teleop/USBCameraStream.swift tools/usb_stream_probe.swift -o build-device/probe
awk '{print $NF}' build-device/usb-cameras.xcconfig | build-device/probe 192.168.123.164 10
```

## 排障

| 提示 | 核对项 |
| --- | --- |
| 前向 USB 图传尚未配对 | 检查构建时是否加载本机配对文件，并核对安装包版本 |
| 证书不匹配、配对失效 | 核对 PC2 主机和配对文件是否来自同一设备，证书或令牌是否已更换 |
| 相机被占用、离线或超时 | 核对设备物理端口、其他采集进程、预览连接数和 8102 网络可达性 |
| 有动捕、没有图像 | 确认「前向广角」已开启。「通透」默认隐藏视频。8012 连接成功只能说明动捕通道在线 |
| 机载记录缺图 | 检查[录制清单](../../../robot_cpp/docs/EPISODES.md)中的缺失统计以及当时的相机状态、存储空间 |
