#!/usr/bin/env bash
# 把 acme.sh 钉到某个 git tag：打印 config/versions.env 里需要的 4 行（commit、URL、脚本 sha256）。
#   scripts/pin-acme.sh 3.1.6
# 需要联网（GitHub）。输出由你人工核对后粘进 config/versions.env。
set -euo pipefail
V="${1:?用法: $0 <acme.sh 版本号，如 3.1.6>}"
C=$(curl -fsSL "https://api.github.com/repos/acmesh-official/acme.sh/git/ref/tags/$V" | jq -r '.object.sha // empty')
[ -n "$C" ] || { echo "找不到 tag $V（注意：master 上的版本号不一定有对应 tag）" >&2; exit 1; }
T=$(curl -fsSL "https://api.github.com/repos/acmesh-official/acme.sh/git/tags/$C" 2>/dev/null | jq -r '.object.sha // empty'); [ -n "$T" ] && C="$T"
S=$(curl -fsSL "https://raw.githubusercontent.com/acmesh-official/acme.sh/$C/acme.sh" | sha256sum | cut -d' ' -f1)
echo "ACME_VERSION=$V"
echo "ACME_COMMIT=$C"
echo "ACME_URL=https://github.com/acmesh-official/acme.sh/archive/$C.tar.gz"
echo "ACME_SCRIPT_SHA256=$S"
