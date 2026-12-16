#!/bin/bash
# build-release.sh — 生成可分发的脱敏安装包 dist/StudyTimer-1.0-arm64.dmg
# 包内只放空白模板配置（零个人信息），ad-hoc 签名（他人电脑可直接校验）
set -e

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$REPO/src/main.swift"
ASSETS="$REPO/assets"
RES="$REPO/resources"
DIST="$REPO/dist"
DMG="$DIST/StudyTimer-1.0-arm64.dmg"

# —— 前置检查 ——
for f in "$SRC" "$ASSETS/Info.plist" "$ASSETS/AppIconV2.icns" \
         "$RES/StudyTimerCore" "$RES/geoip.metadb" "$RES/geosite.dat" \
         "$RES/config.template.yaml"; do
    [ -f "$f" ] || { echo "缺少文件: $f"; exit 1; }
done

# —— 临时组装目录（DMG 根：StudyTimer.app + Applications 软链）——
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/StudyTimerDmg.XXXXXX")"
cleanup() { /bin/rm -r "$ROOT"; }
trap cleanup EXIT
APP="$ROOT/StudyTimer.app/Contents"
mkdir -p "$APP/MacOS" "$APP/Resources"

echo "==> 编译主程序 (arm64)"
swiftc -O -target arm64-apple-macos13.0 "$SRC" -o "$APP/MacOS/StudyTimer"

echo "==> 组装 App（配置只用空白模板，绝不携带个人配置）"
cp "$ASSETS/Info.plist" "$APP/Info.plist"
cp "$ASSETS/AppIconV2.icns" "$APP/Resources/AppIconV2.icns"
cp "$RES/StudyTimerCore" "$APP/Resources/StudyTimerCore"
cp "$RES/geoip.metadb" "$APP/Resources/geoip.metadb"
cp "$RES/geosite.dat" "$APP/Resources/geosite.dat"
cp "$REPO/tools/st-panel.py" "$APP/Resources/st-panel.py"
cp "$RES/config.template.yaml" "$APP/Resources/config.yaml"

echo "==> ad-hoc 签名（先内核后整包，内核哈希与公开版差异化）"
codesign --force -s - "$APP/Resources/StudyTimerCore"
codesign --force --deep -s - "$ROOT/StudyTimer.app"

echo "==> 清除扩展属性"
xattr -cr "$ROOT/StudyTimer.app"

echo "==> 打包 DMG"
ln -s /Applications "$ROOT/Applications"
mkdir -p "$DIST"
hdiutil create -volname "StudyTimer" -srcfolder "$ROOT" -ov -format UDZO "$DMG"

echo "==> 完成: $DMG"
