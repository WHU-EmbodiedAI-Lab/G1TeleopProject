#!/bin/bash
# Upgrade the existing PC2 LibTorch helper. Never start inference or restart g1_server.
set -euo pipefail
umask 077
host="${1:-192.168.123.164}"
[[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || exit 2
cd "$(dirname "$0")/../.."
base="$HOME/.local/share/g1-stage-c"
language=$(python3 - "${2:-$base/mps-right/manifest.json}" <<'PY'
import json, re, sys
with open(sys.argv[1]) as src:
    digest = json.load(src)["model"]["language"]
if not re.fullmatch("[a-f0-9]{64}", digest):
    raise SystemExit("Invalid language fingerprint")
print(digest)
PY
)
table="$language.bf16"
[[ -f "$base/language/$table" && ! -L "$base/language/$table" &&
    $(stat -f "%z" "$base/language/$table") == 622329856 ]] || { echo "Run export_language.py first." >&2; exit 1; }
options=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o ForwardAgent=no -o ConnectTimeout=5
         -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
pin="$HOME/Library/Application Support/local.tealab.G1CameraPreview/known_hosts"
if [[ "$host" == 192.168.123.164 && -f "$pin" && -O "$pin" && ! -L "$pin" ]]; then
    options+=(-o "UserKnownHostsFile=~/.ssh/known_hosts \"$pin\"")
fi
dest="unitree@$host"
ssh "${options[@]}" "$dest" '
    set -eu
    cd "$HOME/.local/share/g1-stage-c/jetson-current"
    test -x run && test -x bin/g1_stage_c && test -d torch/lib || exit 2
    test "$(uname -m)" = aarch64
    if pgrep -x g1_stage_c >/dev/null; then echo "VLA is busy." >&2; exit 1; fi
    flock -n inference.lock true
'
sum=$(shasum -a 256 "$base/language/$table" | cut -d' ' -f1)
# Only the source required to rebuild this helper and one language table cross SSH.
COPYFILE_DISABLE=1 tar -cf - \
    tools/native_n17/{CMakeLists.txt,client.cpp,engine.cpp,engine.hpp,front_rectifier.hpp,rgb.hpp,jetson_run.py} \
    src/n17.cpp include/g1 vendor/nlohmann -C "$base/language" "$table" |
ssh "${options[@]}" "$dest" "table=$table; digest=$sum;"'
    set -eu
    umask 077
    base="$HOME/.local/share/g1-stage-c"
    cd -P "$base/jetson-current"
    exec 5<>inference.lock
    flock -n 5 || exit 1
    if pgrep -x g1_stage_c >/dev/null; then echo "VLA is busy." >&2; exit 1; fi
    stage=$(mktemp -d "$PWD/instructions.XXXXXXXX")
    echo "Stage $stage"
    tar -C "$stage" -xf -
    echo "$digest  $stage/$table" | sha256sum -c -
    nice -n 12 cmake -S "$stage/tools/native_n17" -B "$stage/build" -DCMAKE_BUILD_TYPE=Release \
        -DTORCH_ROOT="$PWD/torch" -DG1_WITH_TENSORRT=OFF
    nice -n 12 cmake --build "$stage/build" --target g1_stage_c -j1
    ldd "$stage/build/g1_stage_c" > "$stage/dependencies"
    grep "libtorch_cuda.so" "$stage/dependencies"
    if grep -q "not found" "$stage/dependencies"; then exit 2; fi
    mkdir -p "$base/language"
    if test -f "$base/language/$table"; then
        echo "$digest  $base/language/$table" | sha256sum -c -
        rm "$stage/$table"
    else
        mv "$stage/$table" "$base/language/$table"
    fi
    mkdir "$stage/previous"
    cp -p run bin/g1_stage_c "$stage/previous"
    if test -f deployment.sha256; then cp -p deployment.sha256 "$stage/previous/"; fi
    install -m 700 "$stage/build/g1_stage_c" "$stage/next-client"
    install -m 700 "$stage/tools/native_n17/jetson_run.py" "$stage/next-run"
    test "$PWD" = "$(readlink -f "$base/jetson-current")"
    mv "$stage/next-client" bin/g1_stage_c
    if ! mv "$stage/next-run" run; then
        cp -p "$stage/previous/g1_stage_c" bin/g1_stage_c
        exit 1
    fi
    sha256sum bin/g1_stage_c run camera/*.json src/config/n17_stats.json left/manifest.json right/manifest.json \
        "$base/language/$table" > "$stage/deployment.sha256"
    mv "$stage/deployment.sha256" deployment.sha256
    sha256sum -c deployment.sha256
    echo "PC2 LibTorch helper updated. Backup: $stage/previous"
'
