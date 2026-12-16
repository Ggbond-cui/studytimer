#!/bin/bash
# check-kernel-update.sh — 手动检查 StudyTimerCore 是否落后 mihomo 上游
# 红线：仅手动运行，禁止挂 launchd 定时（周期性出网 = beacon 特征）
# 升级动作永远手动：本脚本只对比版本并给提示，不下载不替换
set -e

CTL_SOCK="$HOME/Library/Application Support/StudyTimer/.ctl.sock"
PROXY="http://127.0.0.1:37219"

# 本机内核版本（走控制 socket，内核没跑则读二进制 -v）
local_ver=""
if [ -S "$CTL_SOCK" ]; then
    local_ver=$(curl -s --unix-socket "$CTL_SOCK" --max-time 3 http://localhost/version \
        | sed -E 's/.*"version":"([^"]+)".*/\1/')
fi
if [ -z "$local_ver" ]; then
    local_ver=$("$HOME/Documents/github/studytimer/resources/StudyTimerCore" -v 2>/dev/null \
        | head -1 | grep -oE 'v[0-9.]+' | head -1 || true)
fi
[ -n "$local_ver" ] || { echo "无法获取本机内核版本"; exit 1; }

# 上游最新 release（显式走本机代理，不依赖终端环境变量）
remote_raw=$(curl -s -x "$PROXY" --max-time 15 https://api.github.com/repos/MetaCubeX/mihomo/releases/latest \
    | grep '"tag_name"' | head -1 | cut -d'"' -f4)
[ -n "$remote_raw" ] && [ "$remote_raw" != "null" ] || { echo "无法获取上游版本（代理没跑？）"; exit 1; }

lv=$(echo "$local_ver" | tr -d 'v')
rv=$(echo "$remote_raw" | tr -d 'v')

echo "本机 StudyTimerCore : $local_ver"
echo "mihomo 上游最新     : $remote_raw"
if [ "$lv" = "$rv" ]; then
    echo "结论：已是最新。"
else
    echo "结论：有更新。升级为手动操作："
    echo "  1. 下载 $remote_raw 对应 darwin-arm64 二进制"
    echo "     https://github.com/MetaCubeX/mihomo/releases/latest"
    echo "  2. 替换 ~/Documents/github/studytimer/resources/StudyTimerCore"
    echo "  3. 重跑 scripts/build-local.sh 重新打包签名"
fi
