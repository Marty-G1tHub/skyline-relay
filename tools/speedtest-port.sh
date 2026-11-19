#!/usr/bin/env bash
# 同机测速端（如 tracewing，SPEEDTEST_SERVICE）默认关闭，测速时临时打开一个窗口，到点自动关。
#   关闭态 = 服务 disabled + stopped，/etc/nftables.conf 不放行该端口（state.env: SPEEDTEST_PORT / SPEEDTEST_SERVICE）。
#   打开窗口 = systemctl start（不 enable）+ 运行时 nft 规则（不写 /etc/nftables.conf）+ systemd-run 定时 --close；
#             重启 VPS / 重载 nftables 都会自然关掉（服务不自启、运行时规则消失）。家宽 IP 会变，所以不做来源 IP 白名单。
# 用法（VPS 上 root）：
#   tools/speedtest-port.sh [--status]                         当前状态（只读，默认）
#   tools/speedtest-port.sh --setup --port 9527 [--service tracewing]
#                                                              一次性接管：把该端口从 EXTRA_TCP/UDP_PORTS 移出，写入 SPEEDTEST_*，
#                                                              重渲染 nft（先查漂移、nft -c、备份；失败自动回滚），停用并关闭服务
#   tools/speedtest-port.sh --open [--minutes 120]             打开测速窗口（默认 120 分钟后自动 --close；最长 720）
#   tools/speedtest-port.sh --close                            立即关闭（删运行时规则 + disable --now + 取消定时）
# 不改 sshd，不碰 SSH 规则；--setup 每次改 nft 后都检查 SSH 放行规则仍在。
set -euo pipefail
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
HERE="$(dirname "$SELF")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--status; W_P=""; W_S=""; MIN=120
while [ $# -gt 0 ]; do
  case "$1" in
    --status|--setup|--open|--close) MODE="$1"; shift;;
    --port) W_P="$2"; shift 2;;
    --service) W_S="$2"; shift 2;;
    --minutes) MIN="$2"; shift 2;;
    -h|--help) sed -n '2,14p' "$SELF"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ "$(id -u)" -eq 0 ] || die "需要 root"
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
need_cmd nft
load_state
require_managed_install
SSH_TRANSITION=0; grep -q 'dport 22 ' /etc/nftables.conf 2>/dev/null && SSH_TRANSITION=1; export SSH_TRANSITION
TAG="speedtest-window (tools/speedtest-port.sh; runtime only)"
TIMER=skyline-speedtest-close
runtime_handles() { nft -a list chain inet skyline input 2>/dev/null | grep -F "speedtest-window" | sed -nE 's/.*# handle ([0-9]+)$/\1/p'; }
ssh_ok() { nft list table inet skyline | grep -q "tcp dport $SSH_PORT ct state new accept"; }
listening() { ss -Hltnu "sport = :$1" 2>/dev/null | grep -q .; }
status() {
  echo "SPEEDTEST_PORT=${SPEEDTEST_PORT:-未设} SPEEDTEST_SERVICE=${SPEEDTEST_SERVICE:-tracewing}"
  [ -n "${SPEEDTEST_PORT:-}" ] || { echo "未接管（先 --setup --port N）"; return 0; }
  echo "服务: $(systemctl is-active "$SPEEDTEST_SERVICE" 2>/dev/null || true) / $(unit_enabled_state "$SPEEDTEST_SERVICE")"
  listening "$SPEEDTEST_PORT" && echo "端口 $SPEEDTEST_PORT: 有监听" || echo "端口 $SPEEDTEST_PORT: 无监听"
  grep -qE "dport $SPEEDTEST_PORT( |$)" /etc/nftables.conf && echo "nftables.conf: 仍放行（应为不放行）" || echo "nftables.conf: 不放行（默认关闭）"
  if [ -n "$(runtime_handles)" ]; then echo "运行时规则: 已放行（窗口开着）"; else echo "运行时规则: 无（窗口关闭）"; fi
  systemctl list-timers "$TIMER.timer" --no-pager 2>/dev/null | sed -n '2p' | grep -q . && systemctl list-timers "$TIMER.timer" --no-pager | head -2 || true
}
case "$MODE" in
  --status) status; exit 0;;
  --close)
    [ -n "${SPEEDTEST_PORT:-}" ] || die "未接管（先 --setup --port N）"
    for h in $(runtime_handles); do nft delete rule inet skyline input handle "$h"; done
    systemctl disable --now "$SPEEDTEST_SERVICE" >/dev/null 2>&1 || true
    [ "${SKYLINE_SPEEDTEST_FROM_TIMER:-0}" = 1 ] || systemctl stop "$TIMER.timer" >/dev/null 2>&1 || true
    [ -z "$(runtime_handles)" ] || die "运行时规则仍在，请检查: nft -a list chain inet skyline input"
    ! systemctl is-active --quiet "$SPEEDTEST_SERVICE" || die "$SPEEDTEST_SERVICE 仍在运行"
    ssh_ok || warn "找不到 SSH 放行规则（本工具未改动它）"
    log "测速窗口已关闭：$SPEEDTEST_SERVICE 已停用，端口 $SPEEDTEST_PORT 不再放行"; exit 0;;
  --open)
    [ -n "${SPEEDTEST_PORT:-}" ] || die "未接管（先 --setup --port N）"
    [[ "$MIN" =~ ^[0-9]+$ ]] && [ "$MIN" -ge 1 ] && [ "$MIN" -le 720 ] || die "--minutes 应为 1..720"
    systemctl cat "$SPEEDTEST_SERVICE" >/dev/null 2>&1 || die "没有 systemd 服务 $SPEEDTEST_SERVICE"
    systemctl stop "$TIMER.timer" >/dev/null 2>&1 || true; systemctl reset-failed "$TIMER.service" "$TIMER.timer" >/dev/null 2>&1 || true
    systemctl start "$SPEEDTEST_SERVICE"; sleep 2
    systemctl is-active --quiet "$SPEEDTEST_SERVICE" || die "$SPEEDTEST_SERVICE 启动失败（journalctl -u $SPEEDTEST_SERVICE）"
    if [ -z "$(runtime_handles)" ]; then
      nft add rule inet skyline input tcp dport "$SPEEDTEST_PORT" ct state new accept comment "\"$TAG\""
      nft add rule inet skyline input udp dport "$SPEEDTEST_PORT" accept comment "\"$TAG\""
    fi
    ssh_ok || { SKYLINE_SPEEDTEST_FROM_TIMER=1 "$SELF" --close || true; die "加规则后找不到 SSH 放行规则，已关闭窗口"; }
    systemd-run --quiet --unit="$TIMER" --on-active="${MIN}m" --timer-property=AccuracySec=30s \
      --setenv=SKYLINE_SPEEDTEST_FROM_TIMER=1 /bin/bash "$SELF" --close \
      || { SKYLINE_SPEEDTEST_FROM_TIMER=1 "$SELF" --close || true; die "systemd-run 定时关闭失败，已立即关闭窗口"; }
    log "测速窗口已打开：$SPEEDTEST_SERVICE 运行中，TCP/UDP $SPEEDTEST_PORT 放行；${MIN} 分钟后自动关闭（立即关: $0 --close）"
    exit 0;;
esac
# ---------- --setup ----------
[ -n "$W_P" ] || W_P="${SPEEDTEST_PORT:-}"; [ -n "$W_P" ] || die "--setup 需要 --port N"
is_valid_port "$W_P" || die "端口非法: $W_P"
W_S="${W_S:-${SPEEDTEST_SERVICE:-tracewing}}"
systemctl cat "$W_S" >/dev/null 2>&1 || die "没有 systemd 服务 $W_S"
strip() { tr ',' '\n' <<<"${1:-}" | grep -vxF "$W_P" | grep . | paste -sd, - || true; }
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
resolve_params
render_nftables > "$T/nft.cur"
if ! cmp -s "$T/nft.cur" /etc/nftables.conf; then
  diff -u /etc/nftables.conf "$T/nft.cur" | grep -E '^[-+][^-+]' | head -20 >&2 || true
  die "线上 /etc/nftables.conf 与工具包渲染不一致（见上），拒绝改动；先跑 verify-skyline.sh 查漂移"
fi
OLD_TCP="${EXTRA_TCP_PORTS:-}"; OLD_UDP="${EXTRA_UDP_PORTS:-}"; OLD_ACTIVE=0; OLD_ENABLED=0
systemctl is-active --quiet "$W_S" && OLD_ACTIVE=1; systemctl is-enabled --quiet "$W_S" 2>/dev/null && OLD_ENABLED=1
EXTRA_TCP_PORTS=$(strip "$OLD_TCP"); EXTRA_UDP_PORTS=$(strip "$OLD_UDP"); SPEEDTEST_PORT="$W_P"; SPEEDTEST_SERVICE="$W_S"
resolve_params
render_nftables > "$T/nft.new"
grep -qE "dport $W_P( |$)" "$T/nft.new" && die "渲染结果仍放行 $W_P（未改动线上）"
nft -c -f "$T/nft.new" || die "nft -c 失败（未改动线上）"
B="/root/skyline-backup-speedtest-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"; cp -a /etc/nftables.conf "$B/nftables.conf"; nft list ruleset > "$B/ruleset.live" 2>/dev/null || true
log "备份: $B"
rollback() {
  warn "回滚: $*"
  install -m 644 "$B/nftables.conf" /etc/nftables.conf; nft -f /etc/nftables.conf || true
  install -m 600 "$B/state.env" "$STATE_FILE"
  [ "$OLD_ENABLED" = 1 ] && systemctl enable "$W_S" >/dev/null 2>&1 || true
  [ "$OLD_ACTIVE" = 1 ] && systemctl start "$W_S" >/dev/null 2>&1 || true
  die "$*（已回滚，备份 $B）"
}
install -m 644 "$T/nft.new" /etc/nftables.conf; nft -f /etc/nftables.conf || rollback "nft -f 失败"
ssh_ok || rollback "nft 加载后找不到 SSH 放行规则"
nft list chain inet skyline input | grep -qE "dport $W_P " && rollback "nft 仍放行 $W_P"
systemctl disable --now "$W_S" >/dev/null 2>&1 || true
! systemctl is-active --quiet "$W_S" || rollback "$W_S 仍在运行"
save_state
log "已接管：$W_S 默认关闭（disabled），端口 $W_P 不再放行；EXTRA_TCP_PORTS='${EXTRA_TCP_PORTS}' EXTRA_UDP_PORTS='${EXTRA_UDP_PORTS}'"
log "测速时：$0 --open [--minutes 120]；用完 $0 --close（到点也会自动关）"
