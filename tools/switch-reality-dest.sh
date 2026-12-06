#!/usr/bin/env bash
# REALITY 伪装目标（REALITY_DEST）的备用目标管理：检查候选 / 记录备用 / 一键切换（主、备互换）。
# 好的 REALITY 目标：TLS1.3 + X25519 + h2、非 Cloudflare（CF 前置的站点对 REALITY 回源是明显特征）、从 VPS 低延迟、稳定大站。
# 用法（VPS 上 root）：
#   tools/switch-reality-dest.sh --check [HOST]          只读检查 HOST（默认 REALITY_DEST_BACKUP）：TLS1.3/X25519/h2/非 CF/延迟
#   tools/switch-reality-dest.sh --record HOST           检查通过后记为备用（REALITY_DEST_BACKUP，写 state.env；不切换）
#   tools/switch-reality-dest.sh --apply [HOST] --yes    切到 HOST（默认备用）：sing-box check → 备份 → 重启 skyline-box（REALITY 与 HY2 同进程，会短暂中断全部入口，
#                                                        HY2 不受影响）→ 失败自动回滚；原目标自动变成备用。之后必须重新生成客户端（servername 变了）。
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=""; H=""; YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check|--record|--apply) MODE="$1"; shift; if [ $# -gt 0 ] && [[ "$1" != --* ]]; then H="$1"; shift; fi;;
    --yes) YES=1; shift;;
    -h|--help) sed -n '2,9p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ -n "$MODE" ] || { sed -n '2,9p' "$0"; exit 2; }
need_cmd curl; need_cmd openssl
load_state
require_managed_install
H=${H:-${REALITY_DEST_BACKUP:-}}
[ -n "$H" ] || die "没有指定 HOST，state.env 也没有 REALITY_DEST_BACKUP"
[[ "$H" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "HOST 必须是域名: $H"

# 返回 0 = 全部硬条件通过
check_dest() {
  local h="$1" f=0 r v ips cf ms
  echo "== 检查 REALITY 目标 $h"
  r=$(curl -sS -o /dev/null --max-time 10 --tlsv1.3 --http2 -w '%{http_version} %{ssl_verify_result} %{http_code}' "https://$h/" 2>/dev/null || true)
  set -- $r
  if [ "${1:-}" = 2 ] && [ "${2:-}" = 0 ]; then echo "  PASS TLS1.3 + h2 + 证书有效（HTTP ${3:-?}）"; else echo "  FAIL TLS1.3/h2/证书 ('$r')"; f=1; fi
  v=$(echo | timeout 10 openssl s_client -connect "$h:443" -servername "$h" -tls1_3 -groups X25519 -alpn h2 2>/dev/null || true)
  if grep -qiE '(Server Temp Key|Negotiated TLS1.3 group|Peer Temp Key).*X25519' <<<"$v"; then echo "  PASS X25519 密钥交换"; else echo "  FAIL X25519（服务端不接受 X25519）"; f=1; fi
  grep -q 'ALPN protocol: h2' <<<"$v" && echo "  PASS ALPN h2" || { echo "  FAIL ALPN 不是 h2"; f=1; }
  ips=$(getent ahostsv4 "$h" | awk '{print $1}' | sort -u | tr '\n' ' ')
  cf=$(curl -sS -I --max-time 10 "https://$h/" 2>/dev/null | grep -ciE '^(server: cloudflare|cf-ray:)' || true)
  if [ "${cf:-0}" -gt 0 ] || python3 - "$ips" <<'PY'
import ipaddress,sys
cf=["173.245.48.0/20","103.21.244.0/22","103.22.200.0/22","103.31.4.0/22","141.101.64.0/18","108.162.192.0/18","190.93.240.0/20","188.114.96.0/20","197.234.240.0/22","198.41.128.0/17","162.158.0.0/15","104.16.0.0/13","104.24.0.0/14","172.64.0.0/13","131.0.72.0/22"]
nets=[ipaddress.ip_network(c) for c in cf]
sys.exit(0 if any(ipaddress.ip_address(i) in n for i in sys.argv[1].split() for n in nets) else 1)
PY
  then echo "  FAIL 托管在 Cloudflare（REALITY 不宜用 CF 站点）"; f=1; else echo "  PASS 非 Cloudflare"; fi
  ms=$(for _ in 1 2 3; do curl -sS -o /dev/null --max-time 10 -w '%{time_connect}\n' "https://$h/" 2>/dev/null || echo 9; done | sort -n | awk 'NR==2{printf "%d", $1*1000}')
  if [ "${ms:-9999}" -le 30 ]; then echo "  PASS TCP 建连 ${ms}ms（中位数）"; elif [ "${ms:-9999}" -le 80 ]; then echo "  WARN TCP 建连 ${ms}ms（偏高）"; else echo "  FAIL TCP 建连 ${ms:-?}ms（太远）"; f=1; fi
  return $f
}

case "$MODE" in
  --check) check_dest "$H"; exit $?;;
  --record)
    [ "$(id -u)" -eq 0 ] || die "需要 root"; [ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
    [ "$H" != "${REALITY_DEST:-}" ] || die "$H 就是当前 REALITY_DEST"
    check_dest "$H" || die "$H 未通过检查，不记录"
    B="/root/skyline-backup-realitydest-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"; cp -a "$STATE_FILE" "$B/state.env"
    REALITY_DEST_BACKUP="$H"; resolve_params; save_state
    log "已记录 REALITY 备用目标: $H（未切换；切换: $0 --apply --yes）。state 备份: $B"; exit 0;;
esac
# --apply
[ "$(id -u)" -eq 0 ] || die "需要 root"; [ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
[ "${REALITY_ENABLE:-0}" = 1 ] || die "REALITY 未启用"
need_cmd sing-box; need_cmd jq
OLD="$REALITY_DEST"; [ "$H" != "$OLD" ] || die "$H 已是当前目标"
check_dest "$H" || die "$H 未通过检查，不切换"
SC=/usr/local/etc/sing-box/config.json
REALITY_DEST="$H"; REALITY_DEST_BACKUP="$OLD"; resolve_params
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
render_singbox_config > "$T/sb.json"
sing-box check -c "$T/sb.json" >"$T/sc" 2>&1 || { tail -5 "$T/sc" >&2; die "sing-box check 失败（未改动线上）"; }
if grep -qi deprecated "$T/sc"; then cat "$T/sc" >&2; die "sing-box 配置含 deprecated 警告（未改动线上）"; fi
k='[.inbounds[].users, .inbounds[].tls.reality.private_key, .inbounds[].tls.reality.short_id]'
[ "$(jq -c "$k" "$SC")" = "$(jq -c "$k" "$T/sb.json")" ] || die "REALITY 用户/密钥与线上不一致，拒绝继续"
echo "== 将把 REALITY 目标从 $OLD 切到 $H（server_name / handshake.server 变化；密钥不变）"
diff <(jq -S 'del(.inbounds[].users, .inbounds[].tls.reality.private_key, .inbounds[].tls.reality.short_id, .inbounds[].password, .inbounds[].obfs, .outbounds[].password, .outbounds[].username)' "$SC") \
     <(jq -S 'del(.inbounds[].users, .inbounds[].tls.reality.private_key, .inbounds[].tls.reality.short_id, .inbounds[].password, .inbounds[].obfs, .outbounds[].password, .outbounds[].username)' "$T/sb.json") | grep -E '^[<>]' || true
[ "$YES" = 1 ] || { log "未加 --yes：只预览，未改动。"; exit 0; }
B="/root/skyline-backup-realitydest-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$SC" "$B/sing-box-config.json"; cp -a "$STATE_FILE" "$B/state.env"; log "备份: $B"
install -m 640 -o root -g xray "$T/sb.json" "$SC"; systemctl restart skyline-box; sleep 2
if ! systemctl is-active --quiet skyline-box || ! ss -Hltn "sport = :$REALITY_PORT" | grep -q .; then
  install -m 640 -o root -g xray "$B/sing-box-config.json" "$SC"; systemctl restart skyline-box
  die "skyline-box 启动失败，已回滚到 $OLD"
fi
save_state
log "REALITY 目标已切到 $H（备用 = $OLD）。现在必须重新生成客户端（gen-clients.sh），否则 REALITY 节点连不上。"
