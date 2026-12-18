#!/bin/bash
# 运行前用 tools/run_simulator.sh 编译并安装一次。测试不连接机器人。
set -euo pipefail
cd "$(dirname "$0")/.."
sim="${1:-booted}"
bundle=com.yifan.G1Teleop
logdir="$(xcrun simctl get_app_container "$sim" "$bundle" data)/tmp"
for phase in write read hidden reset; do
    log="$logdir/prefs-$phase"
    : > "$log.out"
    : > "$log.err"
    SIMCTL_CHILD_G1_SIM_PREF_CHECK="$phase" SIMCTL_CHILD_G1_SIM_WINDOW_CHECK=0 \
    SIMCTL_CHILD_G1_AUTOCONNECT=0 SIMCTL_CHILD_G1_AUTO_LAUNCH=0 SIMCTL_CHILD_G1_AUTO_IMMERSIVE=0 \
    xcrun simctl launch --terminate-running-process --stdout="$log.out" --stderr="$log.err" "$sim" "$bundle"
    for attempt in {1..50}; do
        if grep -qF '[Prefs]' "$log.out"; then break; fi
        sleep 0.3
    done
    if ! grep -F "[Prefs] PASS $phase" "$log.out"; then
        tail -n 10 "$log.out" "$log.err"
        exit 1
    fi
    # 留出系统异步写回 UserDefaults 的时间，再结束进程。
    sleep 1.5
done
xcrun simctl terminate "$sim" "$bundle"
