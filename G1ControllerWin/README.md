# G1ControllerWin

[G1TeleopProject](../README.md) 的 Windows x64 桌面控制台，与 [Mac 版](../G1Controller/) 共用 PC2 控制协议、机器人模型、相机默认标定和录制格式。

![控制台未连接时的概览，显示参考模型、VLA 任务和录制入口](docs/Overview.png)

图为开发环境运行的界面。未连接时显示参考姿态，电量、关节角度和相机画面要等设备反馈。

## 在 Windows 上使用

1. 使用[源码构建](#从源码构建)生成的 `G1ControllerWin-1.10.5-win32-x64.zip`。可用 `Get-FileHash .\G1ControllerWin-*-win32-x64.zip -Algorithm SHA256` 与同目录的 `.sha256` 比对。
2. 完整解压 ZIP，保留 `resources` 等目录，打开 `G1ControllerWin\G1ControllerWin.exe`。建议使用 Windows 11 x64 和支持 WebGL 2 的显卡驱动。便携包没有单独的实验室代码签名。
3. 在「连接设置」核对机器人地址。PC2 默认为 `192.168.123.164`，SSH 登录用户为 `unitree`。可输入账户密码或选择私钥，首次连接应与 PC2 核对主机指纹。程序仅保存地址、转发端口、私钥路径和已确认的主机指纹。密码与私钥口令不写入配置。
4. 在「相机预览」导入与该机器人对应的 `usb-cameras.xcconfig` 配对文件。关闭程序后需重新导入。配对文件、SSH 凭据、录制、模型权重和语言资源均不随安装包分发。
5. 查看设备反馈，再选择控制模式。连接、浏览录制和启动模型均不会主动发出抓取任务。实际执行前须现场核对机型、模式、支撑、周围空间和硬件急停。

## 操作面板

| 面板 | 用途 |
| --- | --- |
| 概览 | 拖动查看全身或上半身姿态，查看头部广角、持位和双端内存，选择任务，执行摆位、复位双手或垂臂 |
| 手动控制 | 选择仅上肢、移动 + 上肢、全身控制。对可写关节使用加减按钮、角度输入或拖动条，核对实测角和目标角 |
| VLA 任务 | 维护任务列表，输入中文或英文指令，分别配置 Windows 和 PC2 模型目录。先「启动」，等模型就绪后再「发指令」 |
| 关节状态与灵巧手 | 查看 29 个身体关节、双手 12 个电机、触觉、异常状态与原始通道 |
| 相机预览与相机标定 | 按头部广角、左手腕、右手腕分别预览、修改帧率和画质，导入标定目录或恢复默认 |
| 录制资料库 | 查看 PC2 清单，手动单选或多选下载，管理分组、备注、导入、导出、删除和多路同步回放 |
| 数据传输、连接设置与事件记录 | 查看 Windows、头显、API 的双向流量，检查机载启动器、反馈、快捷键、本机 API 与 VLA 日志 |

在「移动 + 上肢」中由原厂步态控制平衡，接管时保持腰部三轴。W/S 前后移动，A/D 左右横移，Q/E 转向。也可以输入距离、角度，调节移动和转向速度。松键、切页或窗口失焦会结束点动。头显跟随移动时，键盘和按钮点动暂停使用。

新版 PC2 支持在「仅上肢」「移动 + 上肢」「全身控制」中授权上肢 VLA。请先暂停 Vision Pro 跟随，再启动模型。全身控制没有步态平衡，需要独立悬挂与支撑。Windows 控制台可以查看 Mac 或 API 发起的「全身运动控制」，该模式由原厂控制全身，不开放上肢 VLA 或关节写入。

切换页面不会主动退出手动接管。离开概览和手动控制时会停止正在执行的上肢 VLA。停止模型、推理异常或单指跟踪异常时，程序保留有效的手动持位续约。单指隔离依赖支持该能力的 PC2 服务。点击「退出接管」后按 PC2 当前模式完成交还，支持平滑退出时会显示相应提示。网络中断、服务失效或软件急停会改变控制权，不能依靠软件保证持续持位。

Windows 已连接时关闭主窗口会收至系统托盘，可从托盘查看状态、急停、结束本机录制或退出。前台用 **Ctrl + .** 或 **0.5 秒内按下、松开、再按空格** 请求软件急停。输入框也响应双空格。全局快捷键为 **Ctrl + Alt + .**，注册情况见「连接设置」。Ctrl + J 打开手动控制，Ctrl + 数字键沿用 Mac 面板顺序。解除软件急停和重新接管是两个独立操作，均以 PC2 实际反馈为准。紧急情况下请使用现场硬件急停。

## 采集、标定和模型

- 顶栏「录制数据」和「30sLive 保存」操作 PC2。前者与头显共用机载录制，后者保存最近最多 30 秒。急停片段另有标记。只有勾选并下载的录制会复制到 Windows。本机回收站和机载回收目录分别管理。
- 本机采集条可单独记录传感器或同步录制头部广角。需要全身、双手和三路相机时使用机载录制。详见[录制格式](../robot_cpp/docs/EPISODES.md)。
- 相机内参与手眼外参来自 [Mac 内置标定](../G1Controller/Sources/G1Controller/Model/FrontCamera)。本机预览、回放和 Windows 推理按所选相机应用校正，原始录制保留。预览帧率和画质独立于推理与机载录制。PC2 推理使用机载端配置，更新 Windows 标定不会改写 PC2。
- Windows 本机推理使用 PyTorch CUDA 或 CPU。请先完成[本机推理环境与词表安装](inference/README.md)。自定义指令包括内置的 12000 可乐放白盘任务，需要本机匹配的分词器，PC2 推理也需要机载端部署相应模型和语言资源。默认路径只用于查找文件。
- [手动控制接口](../G1Controller/docs/ManualControl.md)沿用 Mac 版的手动会话协议。Windows 本地接口不转发 DeepSeek 指令。连接实机后本机 API 监听 `127.0.0.1:18796`，与默认 SSH 转发端口 `18765` 分开。凭据文件路径显示在「连接设置」，仅当前账户可访问。外部控制器须自行维持控制会话。

在 PowerShell 中可以只查询当前手动控制状态。

```powershell
$tokenFile = Join-Path $env:APPDATA 'G1ControllerWin\credentials\manual-api.token'
$token = (Get-Content -LiteralPath $tokenFile -Raw).Trim()
Invoke-RestMethod -Uri 'http://127.0.0.1:18796/v1/manual/status' -Headers @{Authorization = "Bearer $token"}
```

## 从源码构建

检出完整仓库，在 Windows x64 使用 Node.js 24 与 npm。项目直接引用同仓库的 G1 模型、标定及推理统计文件。

```powershell
Set-Location G1ControllerWin
npm ci --ignore-scripts
node node_modules/electron/install.js
npm test
npm run check:ui
npm start
```

运行 `npm run pack:win` 生成 `dist/G1ControllerWin-1.10.5-win32-x64.zip` 和 SHA-256 校验文件。打包脚本核验 Electron 官方 Windows x64 运行时，仅安装生产依赖，支持从 Windows 或 macOS 打包。模型和几何文件的许可见 [UNITREE_LICENSE.txt](../G1Controller/Sources/G1Controller/Model/UNITREE_LICENSE.txt)。

`npm run check:ui` 使用独立临时配置检查 11 个面板，禁用设备连接。协议、文件和界面测试不能验证现场设备的反馈时延、运动效果或制动能力。
