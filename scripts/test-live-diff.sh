#!/usr/bin/env bash
# 只读：把“线上服务器的实际状态”与“工具包渲染的期望配置”做漂移比对（不修改服务器）。
#   scripts/test-live-diff.sh <ssh别名或 user@host>        # 例如 skyline
# 通过 ssh 把 verify-skyline.sh --local --infer 跑在服务器上（只读命令），从服务器当前文件推断参数（域名/端口/密码都不出服务器）。
# 不会运行 --fail-closed-test（那会短暂停止 warp-svc）。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
[ $# -eq 1 ] || { echo "用法: $0 <ssh 主机别名>" >&2; exit 2; }
exec ./verify-skyline.sh --host "$1" --infer
