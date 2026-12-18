#!/usr/bin/env bash
# Fetch existing USB pairing data without changing PC2 or downloading the private key.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
dest="${PC2:-unitree@192.168.123.164}"
options=(-o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o ClearAllForwardings=yes -o ForwardAgent=no)
if [[ -n "${G1_SSH_SOCKET:-}" ]]; then
  options+=(-S "$G1_SSH_SOCKET" -o BatchMode=yes -o ProxyCommand=/usr/bin/false)
elif [[ -f "$HOME/Library/Application Support/local.tealab.G1CameraPreview/known_hosts" ]]; then
  options+=(-o "UserKnownHostsFile=\"$HOME/Library/Application Support/local.tealab.G1CameraPreview/known_hosts\"")
fi
mkdir -p ../../build-device
out=$(mktemp ../../build-device/usb-camera-pair.XXXXXXXX)
trap 'unlink "$out"' EXIT

# PC2 stores the leaf certificate and token in the configured usb_dir.
ssh -T "${options[@]}" -- "$dest" 'bash -se' <<'REMOTE' | LC_ALL=C awk '
    length($0) != 64 || /[^a-f0-9]/ { invalid = 1 }
    NR == 1 { token = $0 }
    NR == 2 { pin = $0 }
    END {
        if (invalid || NR != 2) {
            print "Invalid USB pairing data. Existing settings unchanged." > "/dev/stderr"
            exit 1
        }
        print "G1_USB_TOKEN[sdk=xros*] = " token
        print "G1_USB_PIN[sdk=xros*] = " pin
    }
' > "$out"
set -o pipefail
cd "$HOME/.config/g1-usb-cameras"
token=$(cat token)
printf '%s\n' "$token"
openssl x509 -in cert.pem -outform DER | openssl dgst -sha256 -binary | od -An -v -tx1 | tr -d ' \n'
printf '\n'
REMOTE

mv -f "$out" ../../build-device/usb-cameras.xcconfig
trap - EXIT
echo "Updated build-device/usb-cameras.xcconfig"
