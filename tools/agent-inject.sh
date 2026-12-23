#!/usr/bin/env bash
# 热注入：把 wxagent.dylib 塞进"正在运行"的微信（无需退出、无需重签、无需扫码）。
# 依赖：SIP 关闭（csrutil status → disabled）、/usr/bin/lldb、ad-hoc 签名的 dylib。
set -euo pipefail
cd "$(dirname "$0")/.."

LIB=build/wxagent.dylib
CT="$HOME/Library/Containers/com.tencent.xinWeChat/Data/tmp"
DST="$CT/libwxagent.dylib"

[ -f "$LIB" ] || { echo "先 make agent"; exit 2; }
PID=$(pgrep -f '/Applications/WeChat.app/Contents/MacOS/WeChat$' | head -1 || true)
[ -n "$PID" ] || { echo "微信没在跑（open -a WeChat）"; exit 2; }
echo "target pid=$PID"

mkdir -p "$CT"
cp -f "$LIB" "$DST"

# 同名文件 dlopen 会复用已加载映像，所以每次给个新名字
STAMP="$CT/libwxagent_$(date +%s).dylib"
cp -f "$LIB" "$STAMP"

lldb -b -p "$PID" \
  -o "expr -l objc++ -- (void*)dlopen(\"$STAMP\", 2)" \
  -o detach >/tmp/wxagent-inject.log 2>&1 || true

for i in $(seq 1 20); do
  if PYTHONPATH=src python3 -c "
from wxr import agent as A
import sys
try:
    d = A.call('ping', timeout=3); print(d); sys.exit(0 if d.get('pid') else 1)
except Exception:
    sys.exit(1)" 2>/dev/null; then
    echo "agent 就绪"; exit 0
  fi
  sleep 0.5
done
echo "注入后 10s 内没连上，看 /tmp/wxagent-inject.log"; tail -5 /tmp/wxagent-inject.log; exit 1
