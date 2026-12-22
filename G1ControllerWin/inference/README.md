# Windows 本机 VLA

仅在「VLA 任务」选择本机推理时需要安装这些依赖。使用机载推理时，Windows 端只需启动 G1ControllerWin。两种方式的自定义指令都要在 Windows 安装对应的分词器。

## 安装

使用 Windows x64、Python 3.11 和 PowerShell。切换到本目录，在当前用户下创建专用虚拟环境。

```powershell
$root = Join-Path $env:USERPROFILE '.local\share\g1-stage-c'
py -3.11 -m venv "$root\venv"
$python = Join-Path $root 'venv\Scripts\python.exe'
& $python -m pip install --upgrade pip
```

如需 CUDA，先为该虚拟环境安装适配驱动的 PyTorch CUDA 构建。然后安装本目录列出的依赖。CPU 运行可直接使用下列命令。

```powershell
& $python -m pip install -r .\requirements.txt
& $python -m pip check
```

## 模型和指令

按[项目的导出说明](../../robot_cpp/tools/native_n17/README.md)准备本机可信的 LibTorch 模型。TorchScript 归档会由本机用户权限加载，避免使用来源不明的模型。仓库和安装包不包含权重、词表或用户凭据。默认位置如下，任务中也可指定其他绝对路径。

| 相对 `$root` 的位置 | 内容 |
| --- | --- |
| `windows-right\`、`windows-left\` | 单图模型，每侧有自己的 `manifest.json` 和 `stage_c.pt` |
| `checkpoint-12000\right\`、`checkpoint-12000\left\` | 三相机模型，另须有各自的 `n17_stats.json` |
| `language\tokenizer.json` | 项目导出的 Qwen3-VL 分词器，自定义指令需要 |
| `language\<manifest 中 model.language 的值>.bf16` | 自定义指令和三相机左手默认指令使用的词向量表 |

在「VLA 任务」选择本机、任务侧和模型目录，按需填写指令。模型目录自带的统计量优先，只有单图模型缺少统计文件时才使用项目的默认统计量。执行器读取 `stage_c.pt` 中的单图或三图布局并核对清单。会在内存中将导出图的设备常量和权重移至 CUDA 或 CPU，原文件保持不变。默认优先使用 CUDA，加载或预热失败时会报告错误。TensorRT 的 `stage_c.plan` 和训练原始权重不能直接加载。

三相机任务使用头部、左腕、右腕的标定配置。三套配置要来自同一份 `handeye-extrinsics.json`，内参摘要必须与各自挂载记录一致。模型读取 PC2 的原始 1920×1080 JPEG，校验时间差和摘要后做去畸变、裁剪和缩放，预览帧率和画质不会降低模型输入分辨率。PC2 也需安装同一检查点的训练统计量并启用相应控制接口。

## 执行过程

1. 点击「启动」后，主进程通过私有管道传递凭据。执行器校验模型、标定、统计量及指令，完成两次预热后输出 `ready`。此时尚未请求实机观测或关节动作。
2. 点击「发指令」后，执行器只接受与已预热任务的左右侧、控制权代次和服务实例一致的调度。每轮都从应用的本地 SSH 隧道获取新观测，按项目的 26 维关节顺序反归一化前 16 步，将绝对弧度目标送交 PC2 校验。服务端保留首步、时效和接管检查。主进程须持续保持指令管道打开。执行器在每轮开始和发送请求前检查管道，遇到断开或额外指令即停止。异常不会触发自动重发或重新接管。
3. 日志中的 `model_ms`、`cycle_ms`、`age_ms` 分别反映模型运算、整轮请求和 PC2 侧的观测年龄。动作覆盖 800 毫秒。若 CPU 或 GPU 推理太慢，PC2 可以丢弃过期预测，持续超时会使机器人无法执行模型动作。

本目录的脚本由应用拉起。调度和令牌都通过标准输入交付，无需另建令牌文件或对外开放端口。
