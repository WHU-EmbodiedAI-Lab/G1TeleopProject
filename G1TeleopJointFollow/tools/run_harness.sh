#!/usr/bin/env bash
# 编译并运行联调 harness（和 App 共用 Shared/ 里的同一份代码）
#
#   bash tools/run_harness.sh                           # 连本机 mock
#   bash tools/run_harness.sh 192.168.123.164 8012 90 8 # 连真机器人
#   bash tools/run_harness.sh 192.168.123.164 8012 90 5 1   # 只收不发（机器人不会动）
set -euo pipefail

cd "$(dirname "$0")/.."

HOST="${1:-127.0.0.1}"
PORT="${2:-8012}"
HZ="${3:-90}"
SECONDS_TO_RUN="${4:-6}"
RECV_ONLY="${5:-0}"

echo "[*] 编译 harness…"
swiftc -O -o /tmp/g1_harness \
    Shared/MsgPack.swift \
    Shared/VuerProtocol.swift \
    Shared/VuerClient.swift \
    tools/harness/main.swift

echo "[*] 运行"
exec /tmp/g1_harness "$HOST" "$PORT" "$HZ" "$SECONDS_TO_RUN" "$RECV_ONLY"
