#!/bin/bash
# 双击启动 Harness 工作台。第一次可能需要右键 → 打开，以允许运行。
cd "$(dirname "$0")" || exit 1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v node >/dev/null 2>&1; then
  echo "没有找到 Node.js。请先安装：https://nodejs.org （选 LTS 版本），装好后再双击本文件。"
  read -r -p "按回车关闭…" _
  exit 1
fi
URL="http://127.0.0.1:4317"
if curl -s -o /dev/null "$URL/api/state"; then
  echo "工作台已经在运行，直接打开页面。"
  open "$URL"
  exit 0
fi
( sleep 1; open "$URL" ) &
exec node server.js
