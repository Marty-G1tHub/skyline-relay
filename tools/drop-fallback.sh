#!/usr/bin/env bash
# 临时备用 HY2 端口（--fallback-port，例如 24443）验证完 443 可用后，用本脚本删除：
# 去掉 hy2-xr-tmp 入站 + 路由里的该 tag + nftables 放行行，并记入 state.env（重跑 deploy 不会再加回来）。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
# shellcheck source=lib/common.sh
. ./lib/common.sh
[ "$(id -u)" -eq 0 ] || die "需要 root"
CFG=/usr/local/etc/xray/config.json
load_state
require_managed_install
[ -n "${FALLBACK_PORT:-}" ] || { log "没有备用端口，无需操作"; exit 0; }
old="$FALLBACK_PORT"
T=$(mktemp --suffix=.json)
jq 'del(.inbounds[]|select(.tag=="hy2-xr-tmp")) | (.routing.rules[]|select(.inboundTag!=null)|.inboundTag)|=map(select(.!="hy2-xr-tmp"))' "$CFG" > "$T"
xray run -test -config "$T" >/dev/null 2>&1 || { rm -f "$T"; die "新配置 xray -test 失败，未改动"; }
install -m 640 -o root -g xray "$T" "$CFG"; rm -f "$T"
sed -i '/TEMP hysteria2 fallback/d' /etc/nftables.conf
nft -c -f /etc/nftables.conf && nft -f /etc/nftables.conf
systemctl restart xray
FALLBACK_PORT=""; save_state
log "备用端口 UDP $old 已移除"; ss -lunp | grep -E ":(443|$old) " || true
