#!/usr/bin/env bash
# 遇到未定义变量、命令失败或管道失败时立即停止，避免生成不完整的图表文件。
set -Eeuo pipefail

# 日志和图表都存放在脚本目录下。若无法建立日志目录，至少向原始标准错误报告。
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
error_dir="${script_dir}/error"
if ! mkdir -p -- "$error_dir"; then
  printf 'ERROR: cannot create error log directory: %s\n' "$error_dir" >&2
  exit 1
fi

# 将本次执行的所有标准错误同时写入当日日志并保留在终端。
error_log="${error_dir}/error-$(date '+%Y-%m-%d').log"
exec 3>&2
exec 2> >(tee -a -- "$error_log" >&3)
exec 4>&1
log_writer_pid=$!

# 进度信息始终写到启动脚本时的终端，即使 PHP 标准输出正在写入临时文件。
log_step() {
  printf '[%s] [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&4
}

# 记录未被显式处理的命令失败及其行号；错误详情本身也会通过标准错误进入日志。
handle_unexpected_error() {
  local status=$?
  local line="${BASH_LINENO[0]:-unknown}"
  local failed_command="${BASH_COMMAND:-unknown}"

  trap - ERR
  printf 'ERROR: command failed with exit status %s at line %s: %s\n' \
    "$status" "$line" "$failed_command" >&2
  exit "$status"
}
trap handle_unexpected_error ERR

# 在所有退出路径上清理临时文件，并等待 tee 刷新日志，确保调用方退出后日志可读。
output_file=''
svg_file=''
backup_temp=''
git_output_file=''
cleanup() {
  local exit_status=$?
  local wait_status

  trap - EXIT ERR
  set +e
  if [[ -n "$output_file" ]]; then
    rm -f -- "$output_file" || exit_status=$?
  fi
  if [[ -n "$svg_file" ]]; then
    rm -f -- "$svg_file" || exit_status=$?
  fi
  if [[ -n "$backup_temp" ]]; then
    rm -f -- "$backup_temp" || exit_status=$?
  fi
  if [[ -n "$git_output_file" ]]; then
    rm -f -- "$git_output_file" || exit_status=$?
  fi

  log_step '脚本退出，临时文件清理完成'

  # 先将标准错误切回原始终端，关闭 tee 的输入管道，再等待其退出。
  exec 2>&3
  if wait "$log_writer_pid"; then
    :
  else
    wait_status=$?
    if (( exit_status == 0 )); then
      exit_status=$wait_status
    fi
  fi
  exit "$exit_status"
}
trap cleanup EXIT

log_step "脚本启动；启动时当前目录：$(pwd)"
log_step "脚本所在目录：${script_dir}"

# 只接受一个可选的 MediaWiki 根目录参数，避免路径参数被误解。
if (( $# > 1 )); then
  printf 'Usage: %s [MEDIAWIKI_DIR]\n' "$0" >&2
  exit 2
fi

# 输出固定在脚本所在目录；MediaWiki 根目录按“命令行参数、环境变量、默认值”顺序确定。
mediawiki_dir="${1:-${MEDIAWIKI_DIR:-/var/www/html/mediawiki}}"
chart_file="${script_dir}/chart.svg"
log_step "MediaWiki 目录：${mediawiki_dir}"
log_step "chart.svg 输出路径：${chart_file}"

# 在运行 PHP 前检查 MediaWiki 入口和 PHP CLI，尽早报告环境配置错误。
log_step "检查 MediaWiki 维护入口"
if [[ ! -f "${mediawiki_dir}/maintenance/run.php" ]]; then
  printf 'MediaWiki entry point not found: %s/maintenance/run.php\n' "$mediawiki_dir" >&2
  exit 1
fi
log_step 'MediaWiki 维护入口检查通过'

log_step '检查 PHP CLI'
if ! command -v php >/dev/null 2>&1; then
  printf 'PHP CLI is required but was not found in PATH.\n' >&2
  exit 1
fi
log_step "PHP CLI 路径：$(command -v php)"

# 在生成新文件前先同步当前分支，避免 chart.svg 的本地改动妨碍 git pull。
log_step '检查 Git CLI'
if ! command -v git >/dev/null 2>&1; then
  printf 'Git CLI is required but was not found in PATH.\n' >&2
  exit 1
fi
if ! git -C "$script_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  printf 'Project directory is not a Git working tree: %s\n' "$script_dir" >&2
  exit 1
fi

git_output_file="$(mktemp)"
log_step "在项目目录执行 git pull --no-edit --no-rebase：${script_dir}"
if git -C "$script_dir" pull --no-edit --no-rebase > "$git_output_file" 2>&1; then
  if [[ -s "$git_output_file" ]]; then
    cat -- "$git_output_file" >&4
  fi
  log_step 'git pull 完成'
else
  pull_status=$?
  if [[ -s "$git_output_file" ]]; then
    cat -- "$git_output_file" >&2
  fi
  unmerged_paths="$(git -C "$script_dir" ls-files --unmerged)"

  if [[ -z "$unmerged_paths" ]]; then
    printf 'git pull failed without unresolved merge conflicts; stopping chart generation.\n' >&2
    exit "$pull_status"
  fi

  log_step '检测到未解决的合并冲突，准备将当前 HEAD 强制推送到 origin/push-error'
  push_status=0
  : > "$git_output_file"
  if git -C "$script_dir" push --force origin HEAD:refs/heads/push-error > "$git_output_file" 2>&1; then
    if [[ -s "$git_output_file" ]]; then
      cat -- "$git_output_file" >&4
    fi
    log_step '当前 HEAD 已强制推送到 origin/push-error'
  else
    push_status=$?
    if [[ -s "$git_output_file" ]]; then
      cat -- "$git_output_file" >&2
    fi
    printf 'Failed to force-push current HEAD to origin/push-error.\n' >&2
  fi

  git_dir="$(git -C "$script_dir" rev-parse --absolute-git-dir)"
  if [[ -d "${git_dir}/rebase-merge" || -d "${git_dir}/rebase-apply" ]]; then
    log_step '中止发生冲突的 Git rebase'
    if git -C "$script_dir" rebase --abort; then
      log_step 'Git rebase 已中止'
    else
      abort_status=$?
      printf 'Failed to abort the conflicted Git rebase.\n' >&2
      exit "$abort_status"
    fi
  else
    log_step '中止发生冲突的 Git merge'
    if git -C "$script_dir" merge --abort; then
      log_step 'Git merge 已中止'
    else
      abort_status=$?
      printf 'Failed to abort the conflicted Git merge.\n' >&2
      exit "$abort_status"
    fi
  fi

  if (( push_status != 0 )); then
    exit "$push_status"
  fi

  printf 'Merge conflict saved to origin/push-error; resolve it before rerunning the script.\n' >&2
  exit "$pull_status"
fi

# 图表年份取脚本执行时系统日期的年份，并插入传给 eval.php 的单行 PHP 代码。
current_year="$(date '+%Y')"
log_step "图表年份：${current_year}"
php_code="use MediaWiki\\MediaWikiServices; use MediaWiki\\Title\\Title; use MediaWiki\\Parser\\ParserOptions; echo MediaWikiServices::getInstance()->getParser()->parse(\"{{#contribheatmap: user=kangkk | year=${current_year} }}\", Title::newMainPage(), ParserOptions::newFromAnon())->getContentHolderText();"

# PHP 输出和最终 SVG 都先写入临时文件；退出时清理未完成的临时文件。
# 临时 SVG 位于输出目录，保证最终 mv 在同一文件系统内完成原子替换。
log_step '创建 PHP 输出和 SVG 临时文件'
output_file="$(mktemp)"
svg_file="$(mktemp "${script_dir}/.chart.svg.XXXXXX")"
log_step "PHP 输出临时文件：${output_file}"
log_step "SVG 临时文件：${svg_file}"

# MediaWiki 的 eval.php 从标准输入读取 PHP 代码。保持已验证可用的单行 here-string，
# 使 use 声明与后续调用在同一段输入中执行。
# 若 PHP 命令失败，不改动现有 chart.svg，也不创建其备份。
if (
  log_step "准备进入 MediaWiki 目录：${mediawiki_dir}"
  cd -- "$mediawiki_dir"
  log_step "已进入目录：$(pwd)"
  log_step '执行 MediaWiki PHP 解析命令'
  php maintenance/run.php eval.php <<< "$php_code"
) > "$output_file"; then
  :
else
  status=$?
  printf 'Failed to generate chart; leaving %s unchanged.\n' "$chart_file" >&2
  exit "$status"
fi
log_step 'PHP 命令执行成功，开始从 HTML 输出中提取 SVG'

# 只保留第一个完整的 SVG 元素，丢弃 PHP 输出中的 HTML 文档结构和其他内容。
# 若根元素没有 SVG 命名空间，则补上标准 xmlns，确保独立 SVG 文件可正确渲染。
if ! awk '
  function tag_end(text, i, quote, char) {
    quote = ""
    for (i = 1; i <= length(text); i++) {
      char = substr(text, i, 1)
      if (quote != "") {
        if (char == quote) quote = ""
      } else if (char == "\"" || char == "\047") {
        quote = char
      } else if (char == ">") {
        return i
      }
    }
    return 0
  }
  BEGIN { in_svg = 0; found = 0; complete = 0; svg = "" }
  {
    line = $0
    lower_line = tolower(line)
    if (!in_svg) {
      if (!match(lower_line, /<svg([[:space:]>])/)) next
      in_svg = 1
      found = 1
      line = substr(line, RSTART)
      lower_line = tolower(line)
    }
    if (match(lower_line, /<\/svg[[:space:]]*>/)) {
      fragment = substr(line, 1, RSTART + RLENGTH - 1)
      if (svg == "") svg = fragment
      else svg = svg "\n" fragment
      complete = 1
      opening_end = tag_end(svg)
      if (opening_end == 0) exit
      opening_tag = substr(svg, 1, opening_end)
      if (!match(opening_tag, /[[:space:]]xmlns[[:space:]]*=/)) {
        svg = substr(svg, 1, opening_end - 1) \
          " xmlns=\"http://www.w3.org/2000/svg\"" substr(svg, opening_end)
      }
      printf "%s\n", svg
      exit
    }
    if (svg == "") svg = line
    else svg = svg "\n" line
  }
  END { if (!found || !complete) exit 1 }
' "$output_file" > "$svg_file"; then
  printf 'Failed to extract a complete SVG element from PHP output; leaving %s unchanged.\n' "$chart_file" >&2
  exit 1
fi
log_step 'SVG 提取完成'

# 仅在已有 chart.svg 时备份。先复制到临时文件，再重命名为带时间戳的备份，
# 避免复制中断时留下看似有效的备份文件。
if [[ -f "$chart_file" ]]; then
  log_step "备份现有文件：${chart_file}"
  backup_temp="$(mktemp "${script_dir}/.chart-backup.XXXXXX")"
  cp -p -- "$chart_file" "$backup_temp"
  backup_file="${script_dir}/chart.svg.backup-$(date '+%Y%m%d-%H%M%S')-${backup_temp##*.}.bak"
  mv -- "$backup_temp" "$backup_file"
  backup_temp=''
  log_step "原文件备份完成：${backup_file}"
else
  log_step '未发现现有 chart.svg，跳过备份'
fi

# 新文件已经完整生成且旧文件（若存在）已备份后，才覆盖正式输出。
log_step "覆盖目标文件：${chart_file}"
mv -f -- "$svg_file" "$chart_file"
log_step 'chart.svg 覆盖完成'

# 只清理由本脚本命名的备份；保留最近 7 天（10080 分钟）内的文件。
log_step '清理超过 7 天的旧备份'
find "$script_dir" -maxdepth 1 -type f \
  -name 'chart.svg.backup-*.bak' -mmin +10080 -delete

# 在项目目录中暂存全部变更；仅当确有待提交内容时创建日期提交。
commit_timestamp="$(date '+%Y-%m-%d %H:%M')"
log_step "在项目目录执行 git add .：${script_dir}"
git -C "$script_dir" add .

if git -C "$script_dir" diff --cached --quiet; then
  log_step '没有待提交变更，跳过 git commit'
else
  log_step "执行 git commit -m \"${commit_timestamp}\""
  git -C "$script_dir" commit -m "$commit_timestamp"
fi

# 推送当前分支及其配置的上游；失败时由错误处理记录并返回非零状态。
log_step '执行 git push'
if git -C "$script_dir" push origin main > "$git_output_file" 2>&1; then
  if [[ -s "$git_output_file" ]]; then
    cat -- "$git_output_file" >&4
  fi
else
  push_status=$?
  if [[ -s "$git_output_file" ]]; then
    cat -- "$git_output_file" >&2
  fi
  exit "$push_status"
fi
log_step "执行完成；生成文件：${chart_file}"
