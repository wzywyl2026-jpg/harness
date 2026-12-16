#!/usr/bin/env bash
# 交接检查：三款工具在接手和交回时统一运行，结果为“通过”才能报“已同步”。
# 兼容 macOS 自带 bash 3.2 与 Linux。只依赖 git 和 shasum/sha256sum。
#
# 用法（在项目根目录运行）：
#   .harness/交接检查.sh 检查                      只读，报告当前状态
#   .harness/交接检查.sh 接手 "<设备>" "<工具>"     拉取、核对、登记为当前写入方并上传
#   .harness/交接检查.sh 交回                      核对、清空写入方、上传并确认与远端一致
#   .harness/交接检查.sh 登记素材 <文件>...         把素材的 sha256 写进素材清单
#   .harness/交接检查.sh 上传前                    由 git 上传前钩子自动调用：扫描密钥、核对素材
#
# 并行子任务（负责人在主项目文件夹运行）：
#   .harness/交接检查.sh 开子任务 <编号> [工具] [可改的文件]   新建 task/<编号> 分支和独立工作文件夹
#   .harness/交接检查.sh 取子任务 <编号>                      在另一台 Mac 上取回已开好的子任务
#   .harness/交接检查.sh 子任务                               列出所有子任务及状态
#   .harness/交接检查.sh 合并子任务 <编号>                    核对后合并回主分支（不上传）
#   .harness/交接检查.sh 清理子任务 <编号>                    删除已合并子任务的工作文件夹和分支（先问我）
# 在子任务工作文件夹里，接手、交回、检查的用法不变，状态记在 .harness/任务记录/<编号>.md。
#
# 相关文件：
#   .harness/素材清单.sha256     素材校验值（用“登记素材”生成）
#   .harness/验证命令.txt        每行“名称 | 命令”，交回时逐条运行，失败即不能交回
#   .harness/密钥扫描例外.txt    确认是误报的文件路径，每行一个，只能由我本人添加
#   .harness/hooks/pre-push      git 上传前钩子；“接手”时自动启用
#
# 约定（写在《开发交接.md》里，每项单独一行）：
#   模式：跨设备        或  模式：仅本机
#   约定分支：main
#   当前写入方：无      或  当前写入方：Mac mini / Codex / 2026-11-27 14:10
#
# 退出码：0 通过；1 待同步或需要我决定；2 用法或环境错误。

set -u

HANDOFF="开发交接.md"
MANIFEST=".harness/素材清单.sha256"
LOCK_HOURS=24
ASSET_EXT='glb|gltf|fbx|obj|hdr|exr|ktx2|usdz|mp4|webm'
VERIFY=".harness/验证命令.txt"
EXEMPT=".harness/密钥扫描例外.txt"
HOOKS_DIR=".harness/hooks"
TASKS_DIR=".harness/任务记录"
STATE_FILE="$HANDOFF"   # 子任务工作区里会换成该子任务的记录文件
TASK_ID=""
TAB=$(printf '\t')
# 常见密钥格式。私钥标记拆成两段写，免得脚本扫到自己。
KEY_MARK="-----BEGIN [A-Z ]*PRIVATE"
KEY_MARK="$KEY_MARK KEY-----"
SECRET_RE="$KEY_MARK|sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[A-Za-z0-9-]{10,}"

PROBLEMS=""
WARNINGS=""

say()  { printf '%s\n' "$*"; }
fail() { PROBLEMS="${PROBLEMS}  - $*
"; }
warn() { WARNINGS="${WARNINGS}  - $*
"; }

sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else sha256sum "$1" | awk '{print $1}'; fi
}

to_epoch() { # "YYYY-MM-DD HH:MM" -> 秒；无法解析时输出空
  date -j -f "%Y-%m-%d %H:%M" "$1" +%s 2>/dev/null || date -d "$1" +%s 2>/dev/null || true
}

field() { # 读取《开发交接.md》中“名称：值”一行的值（全角或半角冒号）；$2 可指定另一份文件
  awk -v key="$1" '
    { line = $0; sub(/^[ \t]+/, "", line)
      if (index(line, key "：") == 1) { v = substr(line, length(key "：") + 1) }
      else if (index(line, key ":") == 1) { v = substr(line, length(key ":") + 1) }
      else next
      sub(/^[ \t]+/, "", v); sub(/[ \t\r]+$/, "", v); print v; exit }
  ' "${2:-$STATE_FILE}"
}

set_field() { # 改写一行，不依赖 sed -i（macOS 与 Linux 写法不同）；$3 可指定另一份文件
  target="${3:-$STATE_FILE}"
  tmp="${target}.tmp.$$"
  awk -v key="$1" -v val="$2" '
    BEGIN { done = 0 }
    {
      if (!done && (index($0, key "：") == 1 || index($0, key ":") == 1)) { print key "：" val; done = 1 }
      else print
    }
    END { if (!done) print key "：" val }
  ' "$target" > "$tmp" && mv "$tmp" "$target"
}

finish() {
  say ""
  if [ -n "$WARNINGS" ]; then say "提醒："; printf '%s' "$WARNINGS"; fi
  if [ -n "$PROBLEMS" ]; then
    say "结果：待同步"
    printf '%s' "$PROBLEMS"
    say "以上问题解决前，不要报“已同步”，也不要继续依赖这些内容的步骤。"
    exit 1
  fi
  say "结果：通过"
  exit 0
}

# ---------- 素材核对 ----------
check_assets() {
  if [ ! -f "$MANIFEST" ]; then
    warn "没有素材清单（$MANIFEST）。项目若用到模型、贴图等大素材，请先登记。"
    return
  fi
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    want="${line%%  *}"
    path="${line#*  }"
    n=$((n + 1))
    if [ ! -f "$path" ]; then
      fail "缺素材：$path（本机没有，去《开发交接.md》素材存放位置取回）"
    else
      got=$(sha256 "$path")
      [ "$got" = "$want" ] || fail "素材校验不符：$path（本机版本与清单不一致）"
    fi
  done < "$MANIFEST"
  say "素材清单：核对 $n 项"

  # 代码里引用到的素材，文件名必须出现在清单里
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    refs=$(git ls-files -z -- ':!*.md' ':!.harness/' 2>/dev/null | xargs -0 grep -IhoE "[A-Za-z0-9_./-]+\.($ASSET_EXT)" 2>/dev/null | sed 's#.*/##' | sort -u)
    for r in $refs; do
      if ! awk -v b="$r" '{ p = substr($0, index($0, "  ") + 2); sub(".*/", "", p); if (p == b) f = 1 } END { exit !f }' "$MANIFEST"; then
        fail "代码引用了 $r，但素材清单里没有登记"
      fi
    done
  fi
}

# ---------- git 核对 ----------
GIT_ON=0
BRANCH=""
check_git() {
  mode=$(field "模式")
  if [ "$mode" = "仅本机" ]; then say "模式：仅本机，不检查远端"; return; fi
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then fail "这里不是 git 仓库"; return; fi
  if ! git remote get-url origin >/dev/null 2>&1; then fail "模式是跨设备，但没有配置远端仓库 origin"; return; fi
  GIT_ON=1
  BRANCH=$(field "约定分支")
  [ -n "$BRANCH" ] || { fail "《开发交接.md》里没写“约定分支”"; return; }
  cur=$(git rev-parse --abbrev-ref HEAD)
  [ "$cur" = "$BRANCH" ] || fail "当前在分支 $cur，约定分支是 $BRANCH"

  if ! git fetch --quiet origin "$BRANCH" 2>/dev/null; then
    pend=$(git log --oneline "origin/$BRANCH..HEAD" 2>/dev/null | sed 's/^/      /')
    if [ -n "$pend" ]; then
      fail "拉取远端失败（断网或没有权限）。以下提交还没上传：
$pend"
    else
      fail "拉取远端失败（断网或没有权限），远端状态未知"
    fi
    return
  fi
  ahead=$(git rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 0)
  behind=$(git rev-list --count "HEAD..origin/$BRANCH" 2>/dev/null || echo 0)
  say "分支 $BRANCH：本地领先 $ahead 个提交，落后 $behind 个提交"
  if [ "$ahead" -gt 0 ] && [ "$behind" -gt 0 ]; then
    fail "本地与远端已分叉。不要自动合并，把两边的提交列给我选："
    PROBLEMS="${PROBLEMS}$(git log --oneline "origin/$BRANCH..HEAD" | sed 's/^/      本地 /')
$(git log --oneline "HEAD..origin/$BRANCH" | sed 's/^/      远端 /')
"
  fi
}

dirty_files() { git -c core.quotepath=false status --porcelain 2>/dev/null; }

check_lock_for() { # $1 = 本次要写入的“设备 / 工具”，空表示只读检查
  src="$STATE_FILE"
  if [ "$GIT_ON" = 1 ] && git show "origin/$BRANCH:$STATE_FILE" > ".harness/.远端交接.$$" 2>/dev/null; then
    src=".harness/.远端交接.$$"   # 以远端为准：本机副本可能已过时
  fi
  lock=$(field "当前写入方" "$src")
  rm -f ".harness/.远端交接.$$"
  case "$lock" in ''|'无') say "当前写入方：无"; return 0 ;; esac
  say "当前写入方：$lock"
  who="${lock% / *}"
  when="${lock##* / }"
  if [ -n "$1" ] && [ "$who" = "$1" ]; then return 0; fi
  ts=$(to_epoch "$when")
  if [ -z "$ts" ]; then fail "看不懂写入方的时间“$when”，先问我"; return 1; fi
  age=$(( ( $(date +%s) - ts ) / 3600 ))
  if [ "$age" -lt "$LOCK_HOURS" ]; then
    [ -n "$1" ] && fail "$who 正在写（$age 小时前开始），只读不写，先问我"
  else
    if [ -n "$1" ]; then fail "$who 的写入标记已 $age 小时未更新，可能失效。先告诉我，确认后再接手"
    else warn "写入标记已 $age 小时未更新，可能失效"; fi
  fi
}


# ---------- 密钥拦截 ----------
is_exempt() { [ -f "$EXEMPT" ] && grep -Fxq -- "$1" "$EXEMPT"; }

scan_secrets() { # 参数原样交给 git log，用来指定要扫描的提交范围
  files=$(git -c core.quotepath=false log --format= --name-only --diff-filter=AM "$@" 2>/dev/null | sort -u)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    base="${f##*/}"
    case "$base" in
      .env.example|.env.sample|.env.template) ;;
      .env|.env.*|*.pem|*.p12|*.pfx|id_rsa*|id_ed25519*|id_ecdsa*)
        is_exempt "$f" || fail "疑似密钥文件要上传：$f（确认是误报，由我本人写进 $EXEMPT）" ;;
    esac
  done <<EOF
$files
EOF
  hits=$(git -c core.quotepath=false log -p -U0 --format= --diff-filter=AM "$@" 2>/dev/null \
    | awk '/^\+\+\+ /{ f = substr($0, 7); next } /^\+/{ print f "\t" substr($0, 2) }' \
    | grep -E "${TAB}.*($SECRET_RE)" | cut -f1 | sort -u)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    is_exempt "$f" || fail "疑似密钥内容：$f（有内容符合常见密钥格式；确认是误报，由我本人写进 $EXEMPT）"
  done <<EOF
$hits
EOF
}

# ---------- 钩子 ----------
install_hooks() {
  [ -d "$HOOKS_DIR" ] || return 0
  chmod +x "$HOOKS_DIR"/* 2>/dev/null
  if [ "$(git config core.hooksPath 2>/dev/null)" != "$HOOKS_DIR" ]; then
    git config core.hooksPath "$HOOKS_DIR" && say "已启用上传前钩子（$HOOKS_DIR）"
  fi
}

# ---------- 验证命令 ----------
run_verify() {
  [ -f "$VERIFY" ] || return 0
  out="${TMPDIR:-/tmp}/harness-verify.$$"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    name=$(printf '%s' "${line%%|*}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    vcmd=$(printf '%s' "${line#*|}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    if sh -c "$vcmd" > "$out" 2>&1 < /dev/null; then
      say "验证通过：$name"
    else
      fail "验证未通过：$name（$vcmd）。最后几行输出：
$(tail -n 5 "$out" | sed 's/^/      /')"
    fi
  done < "$VERIFY"
  rm -f "$out"
}


# ---------- 子任务 ----------
valid_id() { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; *) return 0 ;; esac; }
norm_scope() { printf '%s' "$1" | sed 's/[,，、;；]/ /g; s/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//'; }

task_row() { # 从《开发交接.md》分派表读出某行：输出“名称<TAB>执行工具<TAB>可改的文件”
  awk -F'|' -v id="$1" '
    { k = $2; gsub(/^[ \t]+|[ \t]+$/, "", k)
      if (k == id && NF >= 8) {
        for (i = 3; i <= 5; i++) { v[i] = $i; gsub(/^[ \t]+|[ \t]+$/, "", v[i]) }
        print v[3] "\t" v[4] "\t" v[5]; exit } }
  ' "$HANDOFF"
}

set_task_row_status() { # 改写分派表某行的“状态”列；找不到该行时不改
  tmp="${HANDOFF}.tmp.$$"
  awk -F'|' -v OFS='|' -v id="$1" -v st="$2" '
    { k = $2; gsub(/^[ \t]+|[ \t]+$/, "", k)
      if (k == id && NF >= 8) { $7 = " " st " "; found = 1 } print }
    END { exit !found }
  ' "$HANDOFF" > "$tmp" && mv "$tmp" "$HANDOFF" && return 0
  rm -f "$tmp"; return 1
}

in_scope() { # $1 文件，$2 范围（空格分隔；以 / 结尾的是文件夹）
  set -f
  for sc in $2; do
    case "$sc" in
      */) case "$1" in "$sc"*) set +f; return 0 ;; esac ;;
      *)  case "$1" in $sc) set +f; return 0 ;; esac ;;
    esac
  done
  set +f; return 1
}

scopes_overlap() { # 两个范围是否可能改到同一个文件
  set -f
  for a in $1; do for b in $2; do
    if [ "$a" = "$b" ]; then set +f; return 0; fi
    case "$a" in */) case "$b" in "$a"*) set +f; return 0 ;; esac ;; esac
    case "$b" in */) case "$a" in "$b"*) set +f; return 0 ;; esac ;; esac
  done; done
  set +f; return 1
}

fork_base() { # 子任务从主分支分出的位置：本地主分支和远端主分支里取较新的分叉点
  mb=$(field "主分支")
  b1=$(git merge-base "$1" "$mb" 2>/dev/null)
  b2=$(git merge-base "$1" "origin/$mb" 2>/dev/null)
  if [ -n "$b1" ] && [ -n "$b2" ]; then
    if git merge-base --is-ancestor "$b1" "$b2"; then echo "$b2"; else echo "$b1"; fi
  else echo "${b1:-$b2}"; fi
}

check_scope() { # $1 = 子任务的提交（HEAD 或分支名）；检查只改了分派范围内的文件
  scope=$(field "可改的文件")
  base=$(fork_base "$1"); [ -n "$base" ] || { fail "找不到子任务与主分支的分叉点"; return; }
  changed=$(git -c core.quotepath=false diff --name-only "$base" "$1")
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$f" = "$STATE_FILE" ] && continue
    in_scope "$f" "$scope" || fail "改了分派范围以外的文件：$f（子任务只能改：$scope）"
  done <<EOF
$changed
EOF
}

worktree_of() { # 输出某分支所在的工作文件夹（没有则为空）
  git worktree list --porcelain 2>/dev/null | awk -v b="refs/heads/$1" '
    /^worktree / { p = substr($0, 10) } /^branch / { if (substr($0, 8) == b) print p }'
}

link_assets() { # 把主项目里不进 git 的素材以替身方式放进子任务文件夹
  [ -f "$1/$MANIFEST" ] || return 0
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    p="${line#*  }"
    if [ -e "$1/$p" ] && [ ! -e "$2/$p" ]; then
      mkdir -p "$2/$(dirname "$p")" && ln -s "$1/$p" "$2/$p" && n=$((n + 1))
    fi
  done < "$1/$MANIFEST"
  [ "$n" -gt 0 ] && say "已把 $n 个素材链接到子任务文件夹（与主项目共用同一份文件）"
}

require_main() { # 这些命令只能在主项目文件夹、约定分支上运行
  [ -z "$TASK_ID" ] || { say "现在在子任务 $TASK_ID 的工作文件夹里。请到主项目文件夹运行这个命令。"; exit 2; }
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { say "这里不是 git 仓库"; exit 2; }
  MAINB=$(field "约定分支")
  [ -n "$MAINB" ] || { say "《开发交接.md》里没写“约定分支”"; exit 2; }
  [ "$(git rev-parse --abbrev-ref HEAD)" = "$MAINB" ] || { say "主项目当前不在约定分支 $MAINB 上"; exit 2; }
  MODE=$(field "模式")
}

task_ref() { # 选出子任务最新的提交：本地与远端取较新者；分叉时报错
  l="task/$1"; r="origin/task/$1"
  hl=0; hr=0
  git rev-parse --verify --quiet "refs/heads/$l" >/dev/null && hl=1
  git rev-parse --verify --quiet "refs/remotes/$r" >/dev/null && hr=1
  if [ $hl = 1 ] && [ $hr = 1 ]; then
    if git merge-base --is-ancestor "$l" "$r"; then echo "$r"
    elif git merge-base --is-ancestor "$r" "$l"; then echo "$l"
    else echo "DIVERGED"; fi
  elif [ $hl = 1 ]; then echo "$l"
  elif [ $hr = 1 ]; then echo "$r"
  fi
}

record_from_ref() { git show "$1:$TASKS_DIR/$2.md" 2>/dev/null; }

# ---------- 主流程 ----------
cmd="${1:-}"
[ -f "$HANDOFF" ] || { say "找不到 $HANDOFF，请在项目根目录运行"; exit 2; }
case "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" in
  task/*)
    t=$(git rev-parse --abbrev-ref HEAD); t="${t#task/}"
    if [ -f "$TASKS_DIR/$t.md" ]; then TASK_ID="$t"; STATE_FILE="$TASKS_DIR/$t.md"; fi ;;
esac

case "$cmd" in
  检查)
    say "== 交接检查：只读 =="
    if [ -n "$TASK_ID" ]; then
      say "子任务 $TASK_ID（$(field "名称")）：$(field "执行工具") · 状态 $(field "状态")"
      say "只改这些文件：$(field "可改的文件")"
    fi
    check_git
    if [ "$GIT_ON" = 1 ] && [ -n "$(dirty_files)" ]; then warn "本机有未提交的改动"; fi
    if [ -d "$HOOKS_DIR" ] && [ "$(git config core.hooksPath 2>/dev/null)" != "$HOOKS_DIR" ]; then
      warn "上传前钩子还没启用，运行一次“接手”会自动启用"
    elif [ -f "$HOOKS_DIR/pre-push" ] && [ ! -x "$HOOKS_DIR/pre-push" ]; then
      warn "上传前钩子没有执行权限，git 会跳过它。运行一次“接手”会自动修复"
    fi
    check_lock_for ""
    check_assets
    finish
    ;;

  接手)
    dev="${2:-}"; tool="${3:-}"
    [ -n "$dev" ] && [ -n "$tool" ] || { say "用法：$0 接手 \"<设备>\" \"<工具>\""; exit 2; }
    me="$dev / $tool"
    say "== 交接检查：接手（$me）${TASK_ID:+ · 子任务 $TASK_ID} =="
    if [ -n "$TASK_ID" ]; then
      want=$(field "执行工具")
      [ -z "$want" ] || [ "$want" = "$tool" ] || warn "子任务 $TASK_ID 分给的是 $want，现在由 $tool 接手。确认是我同意的改派"
      say "只改这些文件：$(field "可改的文件")"
    fi
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 && install_hooks
    check_git
    if [ "$GIT_ON" = 1 ]; then
      [ -z "$(dirty_files)" ] || fail "本机有未提交的改动，先弄清是谁留下的，再接手"
      if [ -z "$PROBLEMS" ] && [ "${behind:-0}" -gt 0 ] && [ "${ahead:-0}" -eq 0 ]; then
        git merge --ff-only --quiet "origin/$BRANCH" && say "已快进到远端最新版本"
      fi
    fi
    check_lock_for "$me"
    check_assets
    if [ -n "$PROBLEMS" ]; then finish; fi
    set_field "当前写入方" "$me / $(date '+%Y-%m-%d %H:%M')"
    if [ -n "$TASK_ID" ]; then
      set_field "状态" "进行中"
      if [ "$GIT_ON" = 0 ]; then git add "$STATE_FILE" && git commit --quiet -m "交接：$me 开始写入（子任务 $TASK_ID）"; fi
    fi
    if [ "$GIT_ON" = 1 ]; then
      git add "$STATE_FILE" && git commit --quiet -m "交接：$me 开始写入${TASK_ID:+（子任务 $TASK_ID）}" || fail "登记写入方的提交失败"
      HARNESS_IN_CHECK=1 git push --quiet origin "$BRANCH" 2>/dev/null || fail "上传写入标记失败：可能另一台刚抢先上传。先拉取再检查，不要动手"
    fi
    [ -z "$PROBLEMS" ] && say "已登记为当前写入方，可以开始写。"
    finish
    ;;

  交回)
    say "== 交接检查：交回 =="
    check_git
    if [ "$GIT_ON" = 1 ]; then
      others=$(dirty_files | grep -v " $STATE_FILE\$" || true)
      [ -z "$others" ] || fail "还有未提交的改动，先把成果提交再交回：
$(printf '%s\n' "$others" | sed 's/^/      /')"
    fi
    check_assets
    run_verify
    [ "$GIT_ON" = 1 ] && scan_secrets "origin/$BRANCH..HEAD"
    [ -n "$TASK_ID" ] && check_scope HEAD
    if [ -n "$PROBLEMS" ]; then finish; fi
    set_field "当前写入方" "无"
    [ -n "$TASK_ID" ] && set_field "状态" "待负责人验收"
    if [ "$GIT_ON" = 0 ] && [ -n "$TASK_ID" ]; then
      git add "$STATE_FILE"
      git diff --cached --quiet || git commit --quiet -m "交接：交回子任务 $TASK_ID"
    fi
    if [ "$GIT_ON" = 1 ]; then
      git add "$STATE_FILE"
      git diff --cached --quiet || git commit --quiet -m "交接：交回，清空写入方" || fail "交回提交失败"
      if HARNESS_IN_CHECK=1 git push --quiet origin "$BRANCH" 2>/dev/null; then
        git fetch --quiet origin "$BRANCH" 2>/dev/null
        [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$BRANCH")" ] || fail "上传后本地与远端仍不一致"
        [ -z "$(dirty_files)" ] || fail "上传后本机仍有未提交改动"
      else
        fail "上传失败（断网、无权限或远端有新提交），以下提交还在本机：
$(git log --oneline "origin/$BRANCH..HEAD" 2>/dev/null | sed 's/^/      /')"
      fi
    fi
    if [ -z "$PROBLEMS" ]; then
      if [ -n "$TASK_ID" ]; then say "已交回子任务 $TASK_ID：状态改为“待负责人验收”，等负责人合并。"
      else say "已交回：成果和交接已上传，写入方已清空。"; fi
    fi
    finish
    ;;

  上传前)
    say "== 交接检查：上传前（git 钩子自动运行）=="
    zero="0000000000000000000000000000000000000000"
    while read -r lref lsha rref rsha; do
      [ -n "${lsha:-}" ] || continue
      case "$lsha" in *[!0]*) ;; *) continue ;; esac          # 删除远端分支，不扫描
      if [ -n "${rsha:-}" ] && [ "$rsha" != "$zero" ] && git cat-file -e "$rsha" 2>/dev/null; then
        scan_secrets "$rsha..$lsha"
      else
        scan_secrets "$lsha" --not --remotes
      fi
    done
    check_assets
    [ -n "$PROBLEMS" ] && say "上传已拦下。不要用 --no-verify 跳过，把下面的原因告诉我。"
    finish
    ;;

  开子任务)
    tid="${2:-}"
    valid_id "$tid" || { say "用法：$0 开子任务 <编号> [工具] [可改的文件]（编号只用字母、数字、- 和 _，例如 T2）"; exit 2; }
    require_main
    say "== 开子任务 $tid =="
    row=$(task_row "$tid")
    tname=$(printf '%s' "$row" | cut -f1); rtool=$(printf '%s' "$row" | cut -f2); rscope=$(printf '%s' "$row" | cut -f3)
    tool="${3:-$rtool}"; scope=$(norm_scope "${4:-$rscope}")
    [ -n "$row" ] || warn "分派表里没有 $tid 这一行，建议先在《开发交接.md》里写好子任务、完成标准"
    [ -n "$tool" ] || fail "没写由哪款工具做（分派表“执行工具”一栏，或命令第 3 个参数）"
    [ -n "$scope" ] || fail "没写可改的文件（分派表“可改的文件”一栏，或命令第 4 个参数）"
    case "$tool" in Codex|Antigravity|Claude|'') ;; *) warn "执行工具“$tool”不是 Codex、Antigravity、Claude 之一" ;; esac
    [ -z "$(dirty_files | grep -v " $HANDOFF\$")" ] || fail "主项目有未提交的改动，先提交再开子任务（子任务从最新的提交开始）"
    git rev-parse --verify --quiet "refs/heads/task/$tid" >/dev/null && fail "本机已经有子任务分支 task/$tid"
    if [ "$MODE" != "仅本机" ]; then
      git fetch --quiet origin 2>/dev/null || fail "拉取远端失败，无法确认远端是否已有同名子任务"
      git rev-parse --verify --quiet "refs/remotes/origin/task/$tid" >/dev/null && fail "远端已有子任务 task/$tid。要在本机继续做，请用：取子任务 $tid"
      behind=$(git rev-list --count "HEAD..origin/$MAINB" 2>/dev/null || echo 0)
      [ "$behind" -eq 0 ] || fail "主分支落后远端 $behind 个提交，先运行“接手”更新"
    fi
    # 与其他未合并子任务的范围不能重叠
    for oid in $(git for-each-ref --format='%(refname:short)' refs/heads/task/ refs/remotes/origin/task/ 2>/dev/null | sed 's#.*/##' | sort -u); do
      [ "$oid" = "$tid" ] && continue
      b=$(task_ref "$oid"); [ -n "$b" ] && [ "$b" != "DIVERGED" ] || continue
      git merge-base --is-ancestor "$b" HEAD 2>/dev/null && continue
      osc=$(record_from_ref "$b" "$oid" | field "可改的文件" -)
      if [ -n "$osc" ] && scopes_overlap "$scope" "$osc"; then fail "与子任务 $oid 的范围重叠（$oid 可改：$osc）。两个子任务不能改同一个文件"; fi
    done
    top=$(git rev-parse --show-toplevel)
    wt="$(dirname "$top")/$(basename "$top")-$tid"
    [ -e "$wt" ] && fail "文件夹已存在：$wt"
    if [ -n "$PROBLEMS" ]; then finish; fi
    git worktree add --quiet -b "task/$tid" "$wt" HEAD || { fail "新建子任务文件夹失败"; finish; }
    mkdir -p "$wt/$TASKS_DIR"
    cat > "$wt/$TASKS_DIR/$tid.md" <<REC
# 子任务 $tid 记录

> 由交接检查脚本生成。协作者把结果写在本文件，不改《开发交接.md》；只改“可改的文件”列出的文件。

子任务：$tid
名称：${tname:-（见分派表）}
执行工具：$tool
可改的文件：$scope
主分支：$MAINB
约定分支：task/$tid
模式：${MODE:-跨设备}
当前写入方：无
状态：待开始

## 结果与检查

- （做完写在这里：改了什么、怎么检查的、结果如何）

## 断点与下一步

- （暂无）
REC
    ( cd "$wt" && git add "$TASKS_DIR/$tid.md" && git commit --quiet -m "子任务 $tid：开始（$tool）" ) || fail "提交子任务记录失败"
    link_assets "$top" "$wt"
    if [ "$MODE" != "仅本机" ]; then
      ( cd "$wt" && HARNESS_IN_CHECK=1 git push --quiet -u origin "task/$tid" 2>/dev/null ) || fail "上传子任务分支失败（断网或无权限）。本机可以先做，交回时会再上传"
    fi
    if set_task_row_status "$tid" "进行中"; then
      git add "$HANDOFF" && git commit --quiet -m "分派子任务 $tid（$tool）"
    fi
    say "已开子任务 $tid：$tool 只改 $scope"
    say "工作文件夹：$wt"
    say "在工作台左侧该项目下点 $tid，或用 $tool 打开这个文件夹，先运行“接手”。"
    say "分派表已改为“进行中”并提交（本机）；主分支随你下次交回一起上传。"
    finish
    ;;

  取子任务)
    tid="${2:-}"
    valid_id "$tid" || { say "用法：$0 取子任务 <编号>"; exit 2; }
    require_main
    say "== 取子任务 $tid =="
    [ "$MODE" != "仅本机" ] || { say "仅本机模式的项目没有远端，不需要取子任务"; exit 2; }
    git fetch --quiet origin "task/$tid" 2>/dev/null || { fail "远端没有子任务 task/$tid，或拉取失败"; finish; }
    have=$(worktree_of "task/$tid")
    if [ -n "$have" ]; then say "本机已有这个子任务的文件夹：$have"; finish; fi
    top=$(git rev-parse --show-toplevel)
    wt="$(dirname "$top")/$(basename "$top")-$tid"
    [ -e "$wt" ] && { fail "文件夹已存在：$wt"; finish; }
    if git rev-parse --verify --quiet "refs/heads/task/$tid" >/dev/null; then
      git worktree add --quiet "$wt" "task/$tid" || { fail "新建子任务文件夹失败"; finish; }
      ( cd "$wt" && git merge --ff-only --quiet "origin/task/$tid" ) || warn "本机的 task/$tid 与远端不一致，接手时会报出来"
    else
      git worktree add --quiet -b "task/$tid" "$wt" "origin/task/$tid" || { fail "新建子任务文件夹失败"; finish; }
    fi
    ( cd "$wt" && git branch --quiet --set-upstream-to "origin/task/$tid" ) 2>/dev/null
    link_assets "$top" "$wt"
    say "已取回子任务 $tid。工作文件夹：$wt"
    finish
    ;;

  子任务)
    say "== 子任务一览 =="
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { say "这里不是 git 仓库"; exit 2; }
    [ "$(field "模式" "$HANDOFF")" = "仅本机" ] || git fetch --quiet origin 2>/dev/null || warn "拉取远端失败，以下是本机所知的状态"
    mainb=$(field "约定分支" "$HANDOFF")
    ids=$(git for-each-ref --format='%(refname:short)' refs/heads/task/ refs/remotes/origin/task/ 2>/dev/null | sed 's#.*/##' | sort -u)
    [ -n "$ids" ] || { say "（没有子任务）"; exit 0; }
    for id in $ids; do
      ref=$(task_ref "$id")
      if [ "$ref" = "DIVERGED" ]; then say "$id  本机与远端分叉，需要处理"; continue; fi
      rec=$(record_from_ref "$ref" "$id")
      get() { printf '%s\n' "$rec" | awk -v k="$1" 'index($0, k "：") == 1 { print substr($0, length(k "：") + 1); exit }'; }
      st=$(get 状态); [ -n "$st" ] || st="（无记录）"
      git merge-base --is-ancestor "$ref" "$mainb" 2>/dev/null && st="已合并"
      wt=$(worktree_of "task/$id"); [ -n "$wt" ] || wt="（本机没有文件夹）"
      say "$id  $(get 名称) · $(get 执行工具) · $st · 写入方：$(get 当前写入方)"
      say "      可改：$(get 可改的文件)"
      say "      文件夹：$wt"
    done
    exit 0
    ;;

  合并子任务)
    tid="${2:-}"
    valid_id "$tid" || { say "用法：$0 合并子任务 <编号>"; exit 2; }
    require_main
    say "== 合并子任务 $tid =="
    [ -z "$(dirty_files | grep -v " $HANDOFF\$")" ] || { fail "主项目有未提交的改动，先提交再合并"; finish; }
    if [ -n "$(dirty_files)" ]; then git add "$HANDOFF" && git commit --quiet -m "交接：更新《开发交接.md》"; fi
    if [ "$MODE" != "仅本机" ]; then
      git fetch --quiet origin 2>/dev/null || fail "拉取远端失败，无法确认子任务的最新版本"
      behind=$(git rev-list --count "HEAD..origin/$MAINB" 2>/dev/null || echo 0)
      [ "$behind" -eq 0 ] || fail "主分支落后远端 $behind 个提交，先运行“接手”更新"
    fi
    ref=$(task_ref "$tid")
    [ -n "$ref" ] || { fail "找不到子任务 task/$tid"; finish; }
    [ "$ref" != "DIVERGED" ] || { fail "子任务 $tid 在本机和远端分叉了，先让协作者处理"; finish; }
    if [ -n "$PROBLEMS" ]; then finish; fi
    if git merge-base --is-ancestor "$ref" HEAD; then say "子任务 $tid 已经合并过，不需要再合并。"; finish; fi
    rec="${TMPDIR:-/tmp}/harness-rec.$$"
    record_from_ref "$ref" "$tid" > "$rec" || { fail "子任务分支里没有记录文件 $TASKS_DIR/$tid.md"; rm -f "$rec"; finish; }
    st=$(field "状态" "$rec"); wr=$(field "当前写入方" "$rec"); ttool=$(field "执行工具" "$rec")
    [ "$st" = "待负责人验收" ] || fail "子任务 $tid 的状态是“$st”，还没交回（要等“待负责人验收”）"
    [ "$wr" = "无" ] || fail "子任务 $tid 还有写入方：$wr"
    # 范围检查用子任务自己的记录
    STATE_FILE_SAVE="$STATE_FILE"; STATE_FILE="$rec"
    scope=$(field "可改的文件")
    base=$(git merge-base HEAD "$ref")
    changed=$(git -c core.quotepath=false diff --name-only "$base" "$ref")
    handoff_touched=0
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      [ "$f" = "$TASKS_DIR/$tid.md" ] && continue
      if [ "$f" = "$HANDOFF" ]; then handoff_touched=1; continue; fi
      in_scope "$f" "$scope" || fail "子任务改了范围以外的文件：$f（只能改：$scope）"
    done <<EOF
$changed
EOF
    STATE_FILE="$STATE_FILE_SAVE"; rm -f "$rec"
    if [ -n "$PROBLEMS" ]; then finish; fi
    if ! git merge --no-ff --no-commit "$ref" >/dev/null 2>&1; then
      conflicts=$(git -c core.quotepath=false diff --name-only --diff-filter=U)
      git merge --abort 2>/dev/null
      fail "合并有冲突，已取消合并，主分支没有变化。冲突的文件：
$(printf '%s\n' "$conflicts" | sed 's/^/      /')"
      finish
    fi
    if [ "$handoff_touched" = 1 ]; then
      git checkout HEAD -- "$HANDOFF"
      warn "子任务改动了《开发交接.md》，已保留主分支的版本。协作者的结果应写在 $TASKS_DIR/$tid.md"
    fi
    run_verify
    if [ -n "$PROBLEMS" ]; then
      git merge --abort 2>/dev/null
      say "验证没通过，已取消合并，主分支没有变化。"
      finish
    fi
    set_field "状态" "已合并" "$TASKS_DIR/$tid.md"
    set_task_row_status "$tid" "已验收" || warn "分派表里没有 $tid 这一行，状态请手动更新"
    git add "$HANDOFF" "$TASKS_DIR/$tid.md"
    git commit --quiet -m "合并子任务 $tid（$ttool）" || { fail "合并提交失败"; finish; }
    say "已把子任务 $tid 合并进 $MAINB（本机，还没上传）。"
    say "确认无误后运行“交回”上传。清理子任务文件夹前先问我。"
    finish
    ;;

  清理子任务)
    tid="${2:-}"
    valid_id "$tid" || { say "用法：$0 清理子任务 <编号>"; exit 2; }
    require_main
    say "== 清理子任务 $tid =="
    ref=$(task_ref "$tid")
    [ -n "$ref" ] && [ "$ref" != "DIVERGED" ] || { fail "找不到子任务 task/$tid，或本机与远端分叉"; finish; }
    git merge-base --is-ancestor "$ref" HEAD || { fail "子任务 $tid 还没合并进 $MAINB，不能清理"; finish; }
    wt=$(worktree_of "task/$tid")
    if [ -n "$wt" ]; then
      git worktree remove "$wt" 2>/dev/null || { fail "子任务文件夹里还有没提交的改动，没有删除：$wt"; finish; }
      say "已删除文件夹：$wt"
    fi
    git branch -d "task/$tid" >/dev/null 2>&1 && say "已删除本机分支 task/$tid"
    if [ "$MODE" != "仅本机" ] && git rev-parse --verify --quiet "refs/remotes/origin/task/$tid" >/dev/null; then
      HARNESS_IN_CHECK=1 git push --quiet origin --delete "task/$tid" 2>/dev/null && say "已删除远端分支 task/$tid" || warn "远端分支 task/$tid 没删掉（断网或无权限），以后再清理"
    fi
    finish
    ;;

  登记素材)
    shift
    [ $# -gt 0 ] || { say "用法：$0 登记素材 <文件>..."; exit 2; }
    mkdir -p .harness; touch "$MANIFEST"
    for f in "$@"; do
      [ -f "$f" ] || { say "找不到 $f"; exit 2; }
      tmp="$MANIFEST.tmp.$$"
      awk -v p="$f" 'substr($0, index($0, "  ") + 2) != p' "$MANIFEST" > "$tmp"
      printf '%s  %s\n' "$(sha256 "$f")" "$f" >> "$tmp"
      mv "$tmp" "$MANIFEST"
      say "已登记：$f"
    done
    say "记得在《开发交接.md》素材表里写明它们的存放位置。"
    ;;

  *)
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
