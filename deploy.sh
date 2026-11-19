#!/usr/bin/env bash
# skyline-relay公共入口；仅支持通过v2安全闸的安装。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
exec ./deploy-skyline.sh "$@"
