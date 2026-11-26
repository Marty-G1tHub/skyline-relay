#!/usr/bin/env bash
# 临时备用 HY2 端口（--fallback-port，例如 24443）验证完 443 可用后，用本脚本删除：
# 去掉 hy2-fallback 入站 + nftables 放行行，并记入 state.env（重跑 deploy 不会再加回来）。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
# shellcheck source=lib/common.sh
. ./lib/common.sh
[ "$(id -u)" -eq 0 ] || die "需要 root"
CFG=/usr/local/etc/sing-box/config.json
load_state
require_managed_install
[ -n "${FALLBACK_PORT:-}" ] || { log "没有备用端口，无需操作"; exit 0; }
old="$FALLBACK_PORT"
FALLBACK_PORT=""
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf %s "$(render_singbox_config)" > "$T/sb.json"
sing-box check -c "$T/sb.json" >/dev/null 2>&1 || die "新配置 sing-box check 失败，未改动"
BAK="$CFG.bak.$(date +%Y%m%d%H%M%S)"
cp -p "$CFG" "$BAK"
install -m 640 -o root -g xray "$T/sb.json" "$CFG"
sed -i '/TEMP hysteria2 fallback/d' /etc/nftables.conf
nft -c -f /etc/nftables.conf && nft -f /etc/nftables.conf
systemctl restart skyline-box; sleep 2
if ! systemctl is-active --quiet skyline-box; then
  install -m 640 -o root -g xray "$BAK" "$CFG"; systemctl restart skyline-box
  die "skyline-box 启动失败，已回滚"
fi
save_state
log "备用端口 UDP $old 已移除"; ss -lunp | grep -E ":(443|$old) " || true
