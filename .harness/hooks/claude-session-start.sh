#!/usr/bin/env bash
# Claude 会话开始或恢复时自动运行的只读检查。输出会作为上下文交给 Claude。
# 只有正常退出时输出才会交给 Claude，所以无论检查结果如何都以 0 退出。
cd "${CLAUDE_PROJECT_DIR:-.}" || exit 0
echo "【交接检查：会话开始时自动运行，只读】"
if [ -f .harness/交接检查.sh ]; then
  bash .harness/交接检查.sh 检查 2>&1 | head -c 8000
else
  echo "找不到 .harness/交接检查.sh"
fi
echo "以上只是只读检查。动手改文件前，仍要按 AGENTS.md 运行“接手”。"
exit 0
