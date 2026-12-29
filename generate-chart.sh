#!/usr/bin/env bash
# 遇到未定义变量、命令失败或管道失败时立即停止，避免生成不完整的图表文件。
set -euo pipefail

# 只接受一个可选的 MediaWiki 根目录参数，避免路径参数被误解。
if (( $# > 1 )); then
  printf 'Usage: %s [MEDIAWIKI_DIR]\n' "$0" >&2
  exit 2
fi

# 输出固定在脚本所在目录；MediaWiki 根目录按“命令行参数、环境变量、默认值”顺序确定。
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
mediawiki_dir="${1:-${MEDIAWIKI_DIR:-/var/www/html/mediawiki}}"
chart_file="${script_dir}/chart.html"

# 在运行 PHP 前检查 MediaWiki 入口和 PHP CLI，尽早报告环境配置错误。
if [[ ! -f "${mediawiki_dir}/maintenance/run.php" ]]; then
  printf 'MediaWiki entry point not found: %s/maintenance/run.php\n' "$mediawiki_dir" >&2
  exit 1
fi

if ! command -v php >/dev/null 2>&1; then
  printf 'PHP CLI is required but was not found in PATH.\n' >&2
  exit 1
fi

# PHP 输出和最终 HTML 都先写入临时文件；退出时清理未完成的临时文件。
# 临时 HTML 位于输出目录，保证最终 mv 在同一文件系统内完成原子替换。
output_file="$(mktemp)"
html_file=''
backup_temp=''
cleanup() {
  rm -f -- "$output_file"
  if [[ -n "$html_file" ]]; then
    rm -f -- "$html_file"
  fi
  if [[ -n "$backup_temp" ]]; then
    rm -f -- "$backup_temp"
  fi
}
trap cleanup EXIT

html_file="$(mktemp "${script_dir}/.chart.html.XXXXXX")"

# MediaWiki 的 eval.php 从标准输入读取 PHP 代码，因此在 MediaWiki 根目录运行并通过 heredoc 传入代码。
# 若 PHP 命令失败，不改动现有 chart.html，也不创建其备份。
if ! (
  cd -- "$mediawiki_dir"
  php maintenance/run.php eval.php <<'PHP'
use MediaWiki\MediaWikiServices;
use MediaWiki\Title\Title;
use MediaWiki\Parser\ParserOptions;

echo MediaWikiServices::getInstance()
    ->getParser()
    ->parse(
        "{{#contribheatmap: user=kangkk | year=2026 }}",
        Title::newMainPage(),
        ParserOptions::newFromAnon()
    )
    ->getContentHolderText();
PHP
) > "$output_file"; then
  printf 'Failed to generate chart; leaving %s unchanged.\n' "$chart_file" >&2
  exit 1
fi

# 将解析器返回的 HTML 片段放入完整的 HTML 文档结构中。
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

# 仅在已有 chart.html 时备份。先复制到临时文件，再重命名为带时间戳的备份，
# 避免复制中断时留下看似有效的备份文件。
if [[ -f "$chart_file" ]]; then
  backup_temp="$(mktemp "${script_dir}/.chart-backup.XXXXXX")"
  cp -p -- "$chart_file" "$backup_temp"
  backup_file="${script_dir}/chart.html.backup-$(date '+%Y%m%d-%H%M%S')-${backup_temp##*.}.bak"
  mv -- "$backup_temp" "$backup_file"
  backup_temp=''
fi

# 新文件已经完整生成且旧文件（若存在）已备份后，才覆盖正式输出。
mv -f -- "$html_file" "$chart_file"

# 只清理由本脚本命名的备份；保留最近 7 天（10080 分钟）内的文件。
find "$script_dir" -maxdepth 1 -type f \
  -name 'chart.html.backup-*.bak' -mmin +10080 -delete
