# G1 与 BrainCo 运动学模型

[运动解算](../docs/MOTION.md)读取以下三个文件。配置中的 `assets` 指向当前目录，安装时 CMake 保留子目录结构。

| 文件 | 用途 |
| --- | --- |
| [g1_body29_hand14.urdf](g1/g1_body29_hand14.urdf) | G1 双臂运动链、关节限位、惯性和质量 |
| [brainco_left.urdf](brainco_hand/brainco_left.urdf) | 左手关节与联动关系 |
| [brainco_right.urdf](brainco_hand/brainco_right.urdf) | 右手关节与联动关系 |

源文件和引用的网格取自 [Unitree xr_teleoperate 的资产目录](https://github.com/unitreerobotics/xr_teleoperate/tree/817fb00c63cde15e5f24a0f8fa08e1e33ed89d3b/assets)，保留[原许可](LICENSE)。PC2 控制程序只解析运动学和动力学参数，安装时无需复制渲染网格。手部驱动源码对应 [brainco_hand_service](https://github.com/unitreerobotics/brainco_hand_service/tree/d71996b6999edb2f838a3dca3d9621429a2ef966)。
