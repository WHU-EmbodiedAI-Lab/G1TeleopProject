#!/bin/bash
# 续签描述文件 → 构建 → 安装 → 启动，一条命令跑完全程。
#
# 前提：Xcode 里已登录 Apple ID（Settings → Accounts）。
# 免费个人团队的描述文件只有 7 天有效期，过期后 App 会直接启动失败
# （FBSOpenApplicationServiceErrorDomain error 1 / RequestDenied），
# 这一步就是让它自动重新签发。
#
#   bash tools/renew_sign_install.sh
set -euo pipefail

BUNDLE=com.yifan.G1Teleop
cd "$(dirname "$0")/.."
DEVICE="${G1_DEVICE_ID:-}"
if [[ -z "$DEVICE" && -f .g1-device ]]; then
  DEVICE="$(cat .g1-device)"
fi
: "${DEVICE:?请用 G1_DEVICE_ID 指定要安装的 Vision Pro，或在项目目录的 .g1-device 中填写设备标识。}"

echo "==> 1/4 构建（-allowProvisioningUpdates 会顺带续签描述文件）"
xcodebuild -project G1Teleop.xcodeproj -scheme G1Teleop -configuration Debug \
  -destination 'generic/platform=visionOS' -derivedDataPath build-device \
  -allowProvisioningUpdates build 2>&1 | tail -5

APP=build-device/Build/Products/Debug-xros/G1Teleop.app
echo "==> 2/4 产物：$APP ($(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Info.plist") / build $(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Info.plist"))"
echo -n "    描述文件到期："
security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw - 2>/dev/null || echo "读取失败"

echo "==> 3/4 安装"
for i in 1 2 3; do
  if xcrun devicectl device install app --device "$DEVICE" "$APP" 2>&1 | grep -q "App installed"; then
    echo "    安装成功"
    break
  fi
  [ "$i" = 3 ] && { echo "    安装失败，检查头显是否解锁/连接"; exit 1; }
  echo "    第 $i 次失败，重试…"
  sleep 6
done

echo "==> 4/4 启动"
for i in 1 2 3; do
  if xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE" 2>&1 | grep -q "Launched application"; then
    echo "    启动成功"
    exit 0
  fi
  [ "$i" = 3 ] && { echo "    启动失败（设备忙或未信任开发者，戴上头显后重试）"; exit 1; }
  sleep 8
done
