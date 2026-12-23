#!/usr/bin/env bash
# 带 dylib 启动微信副本。必须用副本：原版是 hardened runtime + 库校验。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP=${WXR_APP:-$HOME/Applications/WeChat-wxr.app}
DYLIB="$ROOT/build/wxagent.dylib"

[ -f "$DYLIB" ] || { echo "先 make agent"; exit 1; }
[ -d "$APP" ]   || { echo "没有副本：先 tools/agent-install.sh"; exit 1; }

# 已经在跑就不重复注入（会起第二个实例、抢同一份数据）
if pgrep -f "WeChat-wxr.app/Contents/MacOS/WeChat" >/dev/null; then
  echo "副本已在运行；要重新注入先退出它"
  exit 1
fi

echo "== 注入 $DYLIB"
DYLD_INSERT_LIBRARIES="$DYLIB" \
  "$APP/Contents/MacOS/WeChat" --wxr-agent >/tmp/wechat-wxr.log 2>&1 &
echo "pid=$!  日志：/tmp/wechat-wxr.log"
echo "起来后：wxr agent ping"
