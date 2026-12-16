#!/bin/bash
# build-local.sh — 一键更新本机 /Applications/StudyTimer.app
# 编译 src/main.swift → 同步资源 → 差异化重签（StudyTimerCore 哈希与公开版不同）
# 不触碰 ~/Library/Application Support/StudyTimer/config.yaml（保留个人配置）
set -e

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP="/Applications/StudyTimer.app"
SRC="$REPO/src/main.swift"
PLIST="$REPO/assets/Info.plist"
ICNS="$REPO/assets/AppIconV2.icns"
RES="$REPO/resources"

# —— 前置检查 ——
for f in "$SRC" "$PLIST" "$ICNS" \
         "$RES/StudyTimerCore" "$RES/geoip.metadb" "$RES/geosite.dat"; do
    [ -f "$f" ] || { echo "缺少文件: $f"; exit 1; }
done
[ -d "$APP/Contents/MacOS" ] || { echo "未找到 $APP，请先安装或手动创建目录结构"; exit 1; }
[ -d "$APP/Contents/Resources" ] || mkdir -p "$APP/Contents/Resources"

echo "==> 编译主程序 (arm64)"
swiftc -O -target arm64-apple-macos13.0 "$SRC" -o "$APP/Contents/MacOS/StudyTimer"

echo "==> 同步资源"
cp "$PLIST" "$APP/Contents/Info.plist"
cp "$ICNS" "$APP/Contents/Resources/AppIconV2.icns"
cp "$RES/StudyTimerCore" "$APP/Contents/Resources/StudyTimerCore"
cp "$RES/geoip.metadb" "$APP/Contents/Resources/geoip.metadb"
cp "$RES/geosite.dat" "$APP/Contents/Resources/geosite.dat"
cp "$REPO/tools/st-panel.py" "$APP/Contents/Resources/st-panel.py"

echo "==> 清理冗余资源"
for junk in ASN.mmdb country.mmdb StudyTimer.icns; do
    rm -f "$APP/Contents/Resources/$junk"
done

echo "==> 差异化重签：先独立重签内核，再签整包"
codesign --force -s "cui-local-dev" "$APP/Contents/Resources/StudyTimerCore"
codesign --force --deep -s "cui-local-dev" "$APP"

echo "==> 完成。若 StudyTimer 正在运行，请退出后重新打开以加载新版本。"
