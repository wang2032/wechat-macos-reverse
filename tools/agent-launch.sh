#!/bin/bash
# 重启微信，并在「进程入口」就把 hook + agent 装进去。
# 这样登录/自动登录时 CCKeyDerivationPBKDF 一定会被调到，密钥就能被抓到。
# 用法：tools/agent-launch.sh [--keep]   --keep 表示不先杀现有进程（会失败，仅用于调试）
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=/Applications/WeChat.app/Contents/MacOS/WeChat
HOOK="$ROOT/build/wxhook.dylib"
AGENT="$ROOT/build/wxagent.dylib"
T="$HOME/Library/Containers/com.tencent.xinWeChat/Data/tmp"

[ -f "$HOOK" ]  || { echo "缺少 $HOOK（make hook）"; exit 2; }
[ -f "$AGENT" ] || { echo "缺少 $AGENT（make agent）"; exit 2; }

mkdir -p "$T"
cp "$HOOK"  "$T/libwxhook_boot.dylib"
cp "$AGENT" "$T/libwxagent_boot.dylib"
rm -f "$T/wxkeys.log"

if [ "${1:-}" != "--keep" ]; then
  echo "== 退出微信 =="
  pkill -TERM -f "$BIN" 2>/dev/null || true
  for i in $(seq 1 20); do pgrep -f "$BIN" >/dev/null || break; sleep 0.5; done
  pgrep -f "$BIN" >/dev/null && { echo "微信还在跑，手动退出后再试"; exit 3; }
fi

echo "== 用 lldb 启动并在入口注入 =="
lldb -b \
  -o "process launch --stop-at-entry" \
  -o "breakpoint set -n main" \
  -o "continue" \
  -o "expr -l objc++ -- (void*)dlopen(\"$T/libwxhook_boot.dylib\", 2)" \
  -o "expr -l objc++ -- (void*)dlopen(\"$T/libwxagent_boot.dylib\", 2)" \
  -o "process detach" \
  -- "$BIN" 2>&1 | tail -8

echo
echo "微信已启动（如提示扫码就扫一下）。"
echo "hook 日志：$T/wxkeys.log"
echo "等 20~40 秒后执行："
echo "  PYTHONPATH=src python3 -c \"from wxr import agent as A; print(A.call('ping', timeout=10))\""
