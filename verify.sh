#!/usr/bin/env bash
# 默认只读；故障注入参数仍需明确授权。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
exec ./verify-skyline.sh "$@"
