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
html_file=''
backup_temp=''
cleanup() {
  local exit_status=$?
  local wait_status

  trap - EXIT ERR
  set +e
  if [[ -n "$output_file" ]]; then
    rm -f -- "$output_file" || exit_status=$?
  fi
  if [[ -n "$html_file" ]]; then
    rm -f -- "$html_file" || exit_status=$?
  fi
  if [[ -n "$backup_temp" ]]; then
    rm -f -- "$backup_temp" || exit_status=$?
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
chart_file="${script_dir}/chart.html"
log_step "MediaWiki 目录：${mediawiki_dir}"
log_step "chart.html 输出路径：${chart_file}"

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

# 图表年份取脚本执行时系统日期的年份，并插入传给 eval.php 的单行 PHP 代码。
current_year="$(date '+%Y')"
log_step "图表年份：${current_year}"
php_code="use MediaWiki\\MediaWikiServices; use MediaWiki\\Title\\Title; use MediaWiki\\Parser\\ParserOptions; echo MediaWikiServices::getInstance()->getParser()->parse(\"{{#contribheatmap: user=kangkk | year=${current_year} }}\", Title::newMainPage(), ParserOptions::newFromAnon())->getContentHolderText();"

# PHP 输出和最终 HTML 都先写入临时文件；退出时清理未完成的临时文件。
# 临时 HTML 位于输出目录，保证最终 mv 在同一文件系统内完成原子替换。
log_step '创建 PHP 输出和 HTML 临时文件'
output_file="$(mktemp)"
html_file="$(mktemp "${script_dir}/.chart.html.XXXXXX")"
log_step "PHP 输出临时文件：${output_file}"
log_step "HTML 临时文件：${html_file}"

# MediaWiki 的 eval.php 从标准输入读取 PHP 代码。保持已验证可用的单行 here-string，
# 使 use 声明与后续调用在同一段输入中执行。
# 若 PHP 命令失败，不改动现有 chart.html，也不创建其备份。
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
log_step 'PHP 命令执行成功，已获取图表 HTML'

# 将解析器返回的 HTML 片段放入完整的 HTML 文档结构中。
log_step '将图表 HTML 片段写入基础 DOM 结构'
{
  cat <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Contribution chart</title>
  <link rel="stylesheet" href="https://365.kangwuyi.com/assets/libs/modern-normalize.min.css" />
</head>
<body>
<main>
HTML
  cat -- "$output_file"
  cat <<'HTML'
</main>
</body>
</html>
HTML
} > "$html_file"
log_step '基础 HTML 文档已生成'

# 仅在已有 chart.html 时备份。先复制到临时文件，再重命名为带时间戳的备份，
# 避免复制中断时留下看似有效的备份文件。
if [[ -f "$chart_file" ]]; then
  log_step "备份现有文件：${chart_file}"
  backup_temp="$(mktemp "${script_dir}/.chart-backup.XXXXXX")"
  cp -p -- "$chart_file" "$backup_temp"
  backup_file="${script_dir}/chart.html.backup-$(date '+%Y%m%d-%H%M%S')-${backup_temp##*.}.bak"
  mv -- "$backup_temp" "$backup_file"
  backup_temp=''
  log_step "原文件备份完成：${backup_file}"
else
  log_step '未发现现有 chart.html，跳过备份'
fi

# 新文件已经完整生成且旧文件（若存在）已备份后，才覆盖正式输出。
log_step "覆盖目标文件：${chart_file}"
mv -f -- "$html_file" "$chart_file"
log_step 'chart.html 覆盖完成'

# 只清理由本脚本命名的备份；保留最近 7 天（10080 分钟）内的文件。
log_step '清理超过 7 天的旧备份'
find "$script_dir" -maxdepth 1 -type f \
  -name 'chart.html.backup-*.bak' -mmin +10080 -delete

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
git -C "$script_dir" push origin main
log_step "执行完成；生成文件：${chart_file}"
