#!/usr/bin/env bash
# 用法: set-static-socks.sh HOST PORT [USER PASS]    (密码也可用环境变量 SOCKS_PASS)
#       set-static-socks.sh --remove                 (撤销，Claude 回到走 WARP)
# 作用: 添加 static-socks 出站，并让 Claude/Anthropic 域名固定走它（config/static-socks-domains.txt）。
#       fail-closed: 只有这一条规则，没有 fallback，上游挂了连接直接失败，不会回落 direct/WARP。
# 写入 /root/skyline/state.env + secrets，所以之后重跑 deploy-skyline.sh 结果一致。校验/启动失败自动回滚。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
# shellcheck source=lib/common.sh
. ./lib/common.sh
[ "$(id -u)" -eq 0 ] || die "需要 root"
CFG=/usr/local/etc/sing-box/config.json
load_state
require_managed_install
if [ "${1:-}" = "--remove" ]; then
  STATIC_SOCKS_HOST=""; STATIC_SOCKS_PORT=""; STATIC_SOCKS_USER=""; STATIC_SOCKS_PASS=""
else
  STATIC_SOCKS_HOST="${1:?用法: set-static-socks.sh HOST PORT [USER PASS]}"; STATIC_SOCKS_PORT="${2:?port}"
  STATIC_SOCKS_USER="${3:-}"; STATIC_SOCKS_PASS="${4:-${SOCKS_PASS:-}}"
  is_valid_port "$STATIC_SOCKS_PORT" || die "端口非法"
fi
resolve_params
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
render_singbox_config > "$T/sb.json"
sing-box check -c "$T/sb.json" >"$T/sc.out" 2>&1 || { tail -5 "$T/sc.out" >&2; die "配置校验失败，未做任何修改"; }
if grep -qi deprecated "$T/sc.out"; then cat "$T/sc.out" >&2; die "sing-box 配置含 deprecated 警告，未做任何修改"; fi
B="/root/skyline-backup-staticsocks-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$CFG" "$B/sing-box-config.json"
cp -a "$STATE_FILE" "$B/state.env"
[ -e "$SECRETS_FILE" ] && cp -a "$SECRETS_FILE" "$B/secrets"
install -m 640 -o root -g xray "$T/sb.json" "$CFG"
systemctl restart skyline-box; sleep 2
if systemctl is-active --quiet skyline-box; then
  save_state
  log "OK 已应用 (备份: $B)。验证: 客户端访问 claude.ai，再看 journalctl -u skyline-box 是否命中 static-socks"
else
  install -m 640 -o root -g xray "$B/sing-box-config.json" "$CFG"; systemctl restart skyline-box; die "skyline-box 启动失败，已回滚（备份 $B）"
fi
