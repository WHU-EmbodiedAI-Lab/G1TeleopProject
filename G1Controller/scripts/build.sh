#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${1:-release}"
swift build -c "$configuration"
bin="$(swift build -c "$configuration" --show-bin-path)"
out="$PWD/G1Controller.app"
work="$(mktemp -d "$PWD/.build/pkg.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
pkg="$work/G1Controller.app"
contents="$pkg/Contents"
icons="$work/AppIcon.iconset"
mkdir -p "$icons" "$contents/MacOS" "$contents/Resources"
cp "$bin/G1Controller" "$contents/MacOS/"
login="$contents/Helpers/G1Login.app"
mkdir -p "$login/Contents/MacOS"
cp scripts/LoginInfo.plist "$login/Contents/Info.plist"
swiftc -O -target "$(uname -m)-apple-macosx14.0" scripts/G1Login.swift -o "$login/Contents/MacOS/G1Login"
cp -R Sources/G1Controller/Model "$contents/Resources/"
version="$(grep -o 'version = "[0-9.]*"' Sources/G1Controller/Build.swift | grep -o '[0-9.]*')"
build_number="$(grep -o 'build = "[0-9]*"' Sources/G1Controller/Build.swift | grep -o '[0-9]*')"
cp scripts/Info.plist "$contents/"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build_number" "$contents/Info.plist"
swift scripts/icon.swift "$work/master.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$work/master.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size*2))" "$((size*2))" "$work/master.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/AppIcon.icns"
codesign --force --sign - --identifier com.mesakas.G1Controller.login "$login"
codesign --force --sign - --identifier com.mesakas.G1Controller "$pkg"
codesign --verify --deep --strict "$pkg"
if [[ -e "$out" ]]; then
    [[ ! -L "$out" && "$(plutil -extract CFBundleIdentifier raw "$out/Contents/Info.plist")" == com.mesakas.G1Controller ]] || exit 1
    mv "$out" "$work/old.app"
fi
mv "$pkg" "$out"
echo "$out"
