#!/bin/bash
set -euo pipefail
if [ "$(id -u)" -ne 0 ]; then echo 'Please run this installer with sudo.' >&2; exit 1; fi
root=/home/unitree/g1_visualizer_hand_bridge
test -x "$root/build/g1_brainco_visualizer"
if pgrep -f '(^|/)brainco_hand_server([[:space:]]|$)' >/dev/null; then
  echo 'The original BrainCo driver is already running. Stop it deliberately before installing; no process was killed.' >&2
  exit 1
fi
"$root/build/test_command_gate"
unit=/etc/systemd/system/g1-brainco-visualizer.service
if [ -f "$unit" ] && [ ! -f "$unit.before-visualizer" ]; then cp -p "$unit" "$unit.before-visualizer"; fi
cat > "$unit" <<'UNIT'
[Unit]
Description=G1 BrainCo Visualizer bridge (read-only startup)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=unitree
SupplementaryGroups=dialout
RuntimeDirectory=g1-brainco
RuntimeDirectoryMode=0755
WorkingDirectory=/home/unitree/g1_visualizer_hand_bridge
ExecStart=/home/unitree/g1_visualizer_hand_bridge/build/g1_brainco_visualizer --network_interface eth0
Environment=LD_LIBRARY_PATH=/home/unitree/brainco_hand_service/lib/aarch64:/usr/local/lib
Restart=on-failure
RestartSec=2
TimeoutStopSec=5
NoNewPrivileges=true
ProtectSystem=full
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable g1-brainco-visualizer.service
systemctl restart g1-brainco-visualizer.service
systemctl --no-pager --full status g1-brainco-visualizer.service
echo 'Bridge installed. Startup only reads hands; it never sends a zero/open target.'
