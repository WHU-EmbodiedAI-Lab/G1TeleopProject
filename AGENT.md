# G1TeleopProject 提交与发布规范

## 分支用途

| 分支 | 允许的操作 |
| --- | --- |
| `main` | 所有日常开发、修复、测试与文档都在这里提交。推送前先同步远端并完成相关离线测试。 |
| `Release` | 只接收经过验收、已有稳定版本标签的 `main` 提交。通过快进更新，禁止直接开发、强推和自动跟随 `main`。 |

分支名区分大小写。历史分支保留作追溯，不再作为新功能的提交目标。发布后发现问题，先在 `main` 修复并重新验收。回滚时提交可审查的 revert，再按新版本发布，不改写已共享历史。

## 开始工作

1. 在仓库根目录运行 `git status -sb`、`git worktree list`、`git fetch origin --tags`。先识别未提交工作和机载配置，不覆盖用户改动。
2. 在干净的 `main` 工作树执行 `git merge --ff-only origin/main`。若历史分叉，先检查差异并保留双方工作。
3. 新克隆可运行 `git config --local core.hooksPath .githooks` 启用仓库提交标题检查与稳定分支推送检查。先核对已有 hooks 配置，不覆盖其他团队的检查。Git 钩子只在配置了它的本地克隆生效。

## 提交格式

使用 `类型(范围): 动词开头的具体说明`，范围可省略，破坏性变更在冒号前加 `!`。标题不超过 72 个字符，正文与标题之间空一行。正文记录行为变化、验证方法及仍未验证的硬件条件。上游历史提交、Git 自动生成的合并和回滚说明可保留原文。

- 类型使用 `feat`、`fix`、`refactor`、`perf`、`test`、`docs`、`build`、`ci`、`chore` 或 `revert`。
- 常用范围包括 `pc2`、`mac`、`avp`、`win`、`vla`、`gait`、`api`、`repo`。
- 一个提交处理一个可独立说明的变化。协议、调用端和对应测试须保持兼容，破坏性变更在正文写明迁移方式。

```text
feat(pc2): 在移动模式下支持有里程上限的单次指令

说明控制权、反馈失效和急停时的行为。
记录本地测试结果，列出待现场确认的条件。
```

## 提交前的核对

- 按路径暂存。运行 `git diff --cached --check`、`git diff --cached --stat` 并审阅完整的暂存差异。禁止提交密钥、令牌、配对信息、私有地址、个人签名、模型权重、录制数据、构建目录和安装包。
- Mac 在 `G1Controller` 下运行 `swift test`。功能变更递增 `Build.swift` 中的构建号。需要应用时执行 `./scripts/build.sh`。
- 服务端按 [PC2 构建说明](robot_cpp/README.md) 安装依赖，在仓库根目录运行下列离线检查。保留急停、故障隔离、控制权、样本时效、限位和互斥测试。
- Vision Pro 使用 [头显项目](G1TeleopAVP/README.md) 的离线测试和无签名模拟器构建。Windows 在 `G1ControllerWin` 下安装锁定依赖后运行 `npm test`，界面变更加跑 `npm run check:ui`。
- 运动控制变更先使用内存设备与模拟响应。未经现场授权不连接真机、不部署、不启动电机、不调用真实付费模型。离线结果不得标成真机验收。
- 推送 `git push origin main` 后核对 `git ls-remote origin refs/heads/main` 与本地提交一致。说明测试范围、已知限制和部署状态。

```sh
cmake -S robot_cpp -B robot_cpp/build-offline -DG1_WITH_DDS=OFF -DBUILD_TESTING=ON
cmake --build robot_cpp/build-offline --parallel 4
ctest --test-dir robot_cpp/build-offline --output-on-failure
```

## 稳定版本晋级

维护者确认版本号、变更清单、相关平台测试与回退方案。涉及机器人运动时另需机载构建和受控现场验收记录，包含急停、断链、限距和控制权交接。只对确认稳定的提交运行下列流程。`sha` 指定已验收的完整提交，`tag` 使用 `v主版本.次版本.修订号`。历史版本 `G1ControllerWin-v1.10.5` 是本次建立 `Release` 时的基线。

```sh
set -eu
: "${sha:?请指定已验收的提交}" "${tag:?请指定稳定版标签}"
git fetch origin --tags
git merge-base --is-ancestor "$sha" origin/main
git merge-base --is-ancestor origin/Release "$sha"
git tag -a "$tag" "$sha" -m "G1TeleopProject $tag"
git push --atomic origin "refs/tags/$tag" "$sha:refs/heads/Release"
git ls-remote origin refs/heads/Release "refs/tags/$tag^{}"
```

发布说明列出各平台版本、必需的机载配置、兼容性、测试范围和回退版本。更新 `Release` 与部署机器人分开执行。
