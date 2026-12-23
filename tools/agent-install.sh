#!/usr/bin/env bash
# 把 WeChat.app 复制一份、重签成可以注入 dylib 的副本。
#
# 不改动 /Applications/WeChat.app；副本在 ~/Applications/WeChat-wxr.app。
# 重签会换掉签名，微信的钥匙串条目（登录态的一部分）可能失效 —— 需要重新扫码登录。
set -euo pipefail

SRC=${1:-/Applications/WeChat.app}
DST=${2:-$HOME/Applications/WeChat-wxr.app}
ENT="$(cd "$(dirname "$0")" && pwd)/wxagent.entitlements"

[ -d "$SRC" ] || { echo "找不到 $SRC"; exit 1; }
if [ -e "$DST" ]; then
  echo "已存在 $DST"
  echo "重装：rm -rf \"$DST\" 后再跑；或换个路径：$0 \"$SRC\" /path/WeChat-wxr.app"
  exit 1
fi

echo "== 复制（约 1.4G，用 ditto 保留扩展属性）"
mkdir -p "$(dirname "$DST")"
ditto "$SRC" "$DST"

echo "== 重签（ad-hoc + disable-library-validation）"
codesign --force --deep --sign - --options runtime \
         --entitlements "$ENT" "$DST" 2>&1 | tail -3 || true
codesign --force --sign - --options runtime \
         --entitlements "$ENT" "$DST/Contents/MacOS/WeChat" 2>&1 | tail -3 || true

echo "== 校验"
codesign -v --verbose=2 "$DST" 2>&1 | tail -3 || true
codesign -d --entitlements - "$DST" 2>/dev/null | head -20 || true

cat <<'TIP'

下一步：
  1) 关掉正在运行的微信（⌘Q，确认没有残留进程）
  2) make agent-run          # 带 DYLD_INSERT_LIBRARIES 启动副本
  3) 扫码登录后：wxr agent ping
TIP
