#!/usr/bin/env bash
# 在工程内准备 Python 依赖，不修改全局 Python 或 Xcode 设置。
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    cat <<'HELP'
bash tools/run_simulator.sh                 构建并运行，自动连接本机模拟服务
bash tools/run_simulator.sh --setup         首次运行时按需下载 visionOS 运行时，再构建运行
bash tools/run_simulator.sh --immersive     启动后自动进入沉浸空间，可与 --setup 一起使用
bash tools/run_simulator.sh --mock-only     只启动本机模拟服务，适合从 Xcode 手动运行
G1_SIM_SSID=Office bash tools/run_simulator.sh   以自定的模拟 Wi-Fi 名称测试
G1_SIM_HANDS=1 bash tools/run_simulator.sh --immersive   进入 VR 并显示双手骨架示例
G1_SIM_WINDOW_CHECK=1 bash tools/run_simulator.sh --immersive   自动检查原生窗口开关、随头切换和找回
G1_SIM_VR_CYCLE_CHECK=1 bash tools/run_simulator.sh   自动进出 VR 三次，检查窗口残留和按钮位置
保持终端运行，按 Ctrl+C 停止本机模拟服务。
HELP
    exit 0
fi

if [[ "${1:-}" != "--mock-only" ]]; then
    if ! xcodebuild -license check || ! xcodebuild -checkFirstLaunchStatus; then
        echo "请打开 Xcode，完成许可确认及首次组件安装后重试。" >&2
        exit 1
    fi
fi

python=build-sim/.venv/bin/python3
if [[ ! -x "$python" ]]; then
    "${PYTHON:-python3}" -m venv build-sim/.venv
fi
if ! "$python" -c 'from PIL import Image, ImageDraw' 2>/dev/null; then
    "$python" -m pip --disable-pip-version-check install --only-binary=:all: 'Pillow>=11.3,<14'
fi
exec "$python" -u tools/simulator.py "$@"
