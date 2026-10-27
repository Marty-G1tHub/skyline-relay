#!/usr/bin/env bash
# 启用仓库自带的 git 钩子（.githooks/pre-commit、.githooks/pre-push）：提交/推送前强制跑 scripts/scan-secrets.sh。
# 每个新 clone 都要运行一次：  scripts/install-hooks.sh
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
chmod +x .githooks/* scripts/scan-secrets.sh
git config core.hooksPath .githooks
echo "core.hooksPath = $(git config core.hooksPath)"
[ -r .scan-extra ] || echo "提示：请创建 .scan-extra（已 gitignore），逐行写入真实服务器 IP、sslip 域名（点分与短横线两种）等字面量。"
