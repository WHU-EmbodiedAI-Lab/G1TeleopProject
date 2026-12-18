#!/usr/bin/env bash
# 在 Finder 中双击即可启动模拟器和仅限本机的配套服务。
set -euo pipefail
cd "$(dirname "$0")"
exec bash tools/run_simulator.sh --setup --immersive
