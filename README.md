# MediaWiki Chart Generator

`generate-chart.sh` 通过 MediaWiki 的维护脚本生成贡献热力图，并将解析结果写入脚本所在目录的 `chart.html`。

## 环境要求

- Bash
- PHP CLI
- 可访问的 MediaWiki 安装目录，其中包含 `maintenance/run.php`
- 运行脚本的用户对脚本所在目录具有写权限

## 使用方法

使用默认 MediaWiki 目录 `/var/www/html/mediawiki`：

```bash
./generate-chart.sh
```

通过参数指定 MediaWiki 根目录：

```bash
./generate-chart.sh /path/to/mediawiki
```

也可以通过 `MEDIAWIKI_DIR` 环境变量指定目录：

```bash
MEDIAWIKI_DIR=/path/to/mediawiki ./generate-chart.sh
```

目录配置的优先级为：命令行参数、`MEDIAWIKI_DIR` 环境变量、默认目录。无论 MediaWiki 安装目录在哪里，输出文件都位于脚本所在目录。

## 定时调度

编辑当前运行用户的 crontab：

```bash
crontab -e
```

添加以下任务，使脚本每天凌晨 5 点运行一次：

```cron
0 5 * * * /home/kangwuyi/mediawikichart-api/generate-chart.sh /var/www/html/mediawiki >/dev/null 2>&1
```

`0 5 * * *` 表示每天 05:00，时间按服务器本地时区计算。此示例将终端输出交给 cron 丢弃；脚本错误仍会写入 `error/error-YYYY-MM-DD.log`。请确保 crontab 所属用户可执行脚本、写入项目目录，并且 cron 环境能够找到 PHP 和 Git。由于脚本会执行 `git push`，还需为该用户配置可非交互使用的 Git 凭据（例如 SSH key）。

## 生成和备份行为

脚本在 MediaWiki 根目录执行 `php maintenance/run.php eval.php`，以单行 here-string 通过标准输入提交 PHP 代码（与已验证可用的命令保持一致），解析 `{{#contribheatmap: user=kangkk | year=<系统当前年份> }}`，并将返回的 HTML 片段放入包含 `DOCTYPE`、`html`、`head` 和 `body` 的基础 HTML 文档中。年份在每次运行时通过系统日期动态获取。

PHP 命令成功后，脚本才会更新 `chart.html`：

1. 若 `chart.html` 已存在，先保留其权限和时间等属性，创建同目录备份，命名格式为 `chart.html.backup-YYYYMMDD-HHMMSS-随机标识.bak`。
2. 将生成的新 HTML 原子替换为 `chart.html`。
3. 删除超过 7 天（10080 分钟）的、符合上述命名格式的备份。

PHP 命令失败时，现有 `chart.html` 保持不变。脚本也会检查 MediaWiki 入口和 PHP CLI；检查失败会输出错误并退出。

## Git 提交和推送

生成图表前，脚本先在项目目录执行 `git pull --no-edit --no-rebase`。若拉取产生未解决的 merge 冲突，脚本会将当前 `HEAD` 强制推送到 `origin/push-error`（远程分支不存在时自动创建），然后中止本地 merge 并停止本次运行；解决冲突后可重新执行脚本。若 `git pull` 因网络、认证等原因失败但没有未解决冲突，脚本会报错停止，不会改写 `push-error`。

成功生成并覆盖 `chart.html`、完成旧备份清理后，脚本会在脚本所在项目目录执行 `git add .`。若有已暂存变更，则以运行时的本地时间 `YYYY-MM-DD HH:MM` 作为提交信息执行 `git commit -m`；若没有变更，则跳过空提交。随后执行 `git push origin main`。Git 操作失败会使脚本报错退出，并记录错误日志。

## 执行进度

脚本会在终端逐步打印带时间戳的 `[INFO]` 信息，包括启动时当前目录、脚本目录、MediaWiki 目录、PHP CLI 检查、进入 MediaWiki 目录、执行 PHP 命令、备份、覆盖 `chart.html`、清理旧备份及 Git 提交和推送等步骤。即使 PHP 输出被重定向到临时文件，进度信息仍会显示在终端。

## 错误日志

脚本会将标准错误输出和未预期的命令失败信息同时写入终端及脚本目录下的 `error/` 文件夹。日志按日期分文件，命名格式为 `error-YYYY-MM-DD.log`，例如 `error/error-2026-12-29.log`。日志会追加写入；正常执行且没有错误输出时，日志文件可能为空。
