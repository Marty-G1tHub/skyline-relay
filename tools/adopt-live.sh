#!/usr/bin/env bash
# v2禁止猜测参数后直接接管旧安装；保留入口给出明确的安全提示。
set -euo pipefail
printf '%s\n' '已停用在线收编：请先阅读docs/migration-v2.md，离线审查状态、凭据及服务路径；此命令没有修改任何文件或服务。' >&2
exit 1
