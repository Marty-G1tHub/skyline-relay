#!/usr/bin/env bash
# 把“不是用本工具包部署的老机器”收编：从线上文件反推参数，写入 $EDGE_DIR/state.env 与 secrets（600）。
# 只写这两个文件，不改任何服务/配置；已存在则拒绝覆盖（--force 覆盖）。之后就可以直接运行 deploy-edge.sh（幂等，只补差异）。
#   NODE_NAME=HY2-LA-WARP tools/adopt-live.sh [--force]
# 注意：不推断新功能（伪装/访问日志/跳跃/REALITY/AI-IP）——这些在 state 里留空，由 deploy-edge.sh 默认值或参数决定。
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
[ "$(id -u)" -eq 0 ] || die "需要 root"
if [ -e "$STATE_FILE" ] && [ "${1:-}" != "--force" ]; then die "$STATE_FILE 已存在（--force 覆盖）"; fi
C=/usr/local/etc/xray/config.json
[ -r "$C" ] || die "没有 $C"
SSH_PORT=$(sshd -T | awk '$1=="port" && $2!=22{print $2; exit}'); : "${SSH_PORT:=22}"
HY2_PORT=$(jq -r '.inbounds[]|select(.tag=="hy2-xr")|.port' "$C")
HY2_PASSWORD=$(jq -r '.inbounds[]|select(.tag=="hy2-xr")|.settings.users[0].auth' "$C")
FALLBACK_PORT=$(jq -r '.inbounds[]|select(.tag=="hy2-xr-tmp")|.port // empty' "$C")
DOMAIN=$(jq -r '.inbounds[]|select(.tag=="hy2-xr")|.streamSettings.tlsSettings.certificates[0].certificateFile' "$C" | awk -F/ '{print $(NF-1)}')
SERVER_IP=$(detect_server_ip) || die "探测不到公网 IP"
SSH_CLOSED=0; grep -q 'dport 22 ' /etc/nftables.conf 2>/dev/null || SSH_CLOSED=1
WITH_SUB=0; [ -f /etc/systemd/system/edge-sub.service ] && WITH_SUB=1
ACME_EMAIL=$(sed -nE "s/^ACCOUNT_EMAIL='?([^']*)'?$/\1/p" /root/.acme.sh/account.conf 2>/dev/null | head -1 || true)
so=$(jq -r '.outbounds[]|select(.tag=="static-socks")|.settings|"\(.address) \(.port) \(.user // "") \(.pass // "")"' "$C" 2>/dev/null | head -1 || true)
if [ -n "$so" ]; then read -r STATIC_SOCKS_HOST STATIC_SOCKS_PORT STATIC_SOCKS_USER STATIC_SOCKS_PASS <<<"$so"; fi
NODE_NAME="${NODE_NAME:-HY2-EDGE-WARP}"
[ "$WITH_SUB" = 1 ] && [ -f "$EDGE_DIR/sub.env" ] && SUB_TOKEN=$(sed -nE 's/^EDGE_SUB_TOKEN=(.*)$/\1/p' "$EDGE_DIR/sub.env")
export SERVER_IP DOMAIN SSH_PORT HY2_PORT HY2_PASSWORD FALLBACK_PORT SSH_CLOSED ACME_EMAIL WITH_SUB NODE_NAME SUB_TOKEN=${SUB_TOKEN:-}
save_state
echo "已写入 $STATE_FILE 与 $SECRETS_FILE（DOMAIN=$DOMAIN SSH_PORT=$SSH_PORT HY2_PORT=$HY2_PORT 备用=${FALLBACK_PORT:-无} SSH_CLOSED=$SSH_CLOSED）"
