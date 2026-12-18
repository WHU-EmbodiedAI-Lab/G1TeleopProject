#!/usr/bin/env bash
# Advertise just the launcher service on the LAN. Does not access robot motion.
set -euo pipefail
cd "$(dirname "$0")"
dest="${PC2:-unitree@192.168.123.164}"
options=(-o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o ClearAllForwardings=yes -o ForwardAgent=no)
if [[ -n "${G1_SSH_SOCKET:-}" ]]; then
  options+=(-S "$G1_SSH_SOCKET" -o BatchMode=yes -o ProxyCommand=/usr/bin/false)
elif [[ -f "$HOME/Library/Application Support/local.tealab.G1CameraPreview/known_hosts" ]]; then
  options+=(-o "UserKnownHostsFile=\"$HOME/Library/Application Support/local.tealab.G1CameraPreview/known_hosts\"")
fi
ssh -T "${options[@]}" -- "$dest" '
set -eu
test -x /usr/bin/avahi-publish-service
systemctl is-active --quiet avahi-daemon
name=g1-teleop-bonjour.service
d="$HOME/.config/systemd/user"
mkdir -p "$d"
tmp=$(mktemp "$d/g1-bonjour.XXXXXXXX")
cat > "$tmp"
if ! cmp -s "$tmp" "$d/$name"; then
  install -m 600 "$tmp" "$d/$name"
  systemctl --user daemon-reload
  systemctl --user restart "$name"
fi
unlink "$tmp"
systemctl --user enable --now "$name"
systemctl --user is-active "$name"
' < g1-teleop-bonjour.service
