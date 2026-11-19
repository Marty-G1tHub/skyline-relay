#!/usr/bin/env bash
# HY2 + Salamander 冷备（SALAMANDER_PORT / SALAMANDER_ENABLE）单独开关。
# 冷备 = 独立服务 xray-salamander（独立配置 /usr/local/etc/xray/salamander.json，单入站 + finalmask salamander 混淆，
#        路由/出站与主 xray 相同），跑在独立 UDP 端口；主 xray（HY2 443 / 备用端口 / 跳跃段）完全不动。
# 默认 OFF：--prepare 只装配置与单元（服务 disabled、nft 不放行、端口无监听），主节点被 QoS/封锁时再 --enable。
# 用法（VPS 上 root）：
#   tools/salamander.sh [--status]              当前状态（只读，默认）
#   tools/salamander.sh --prepare [--port N]    准备冷备（默认端口 = state.env 的 SALAMANDER_PORT，未设则 20443）；生成混淆密码；不启用
#   tools/salamander.sh --enable                启动 xray-salamander + nft 放行该 UDP 端口（先校验 nft 无漂移、nft -c、备份；失败自动回滚）
#   tools/salamander.sh --disable               停服务 + nft 撤销放行（配置保留，随时可再 --enable）
# 启用/准备后在本地重新生成客户端（gen-clients.sh 会多出 *-hy2-salamander.yaml/.json/.txt 冷备节点）。不改 sshd；nft 只增删这一条规则。
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--status; W_P=""
while [ $# -gt 0 ]; do
  case "$1" in
    --status|--prepare|--enable|--disable) MODE="$1"; shift;;
    --port) W_P="$2"; shift 2;;
    -h|--help) sed -n '2,12p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ "$(id -u)" -eq 0 ] || die "需要 root"
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
need_cmd jq; need_cmd xray; need_cmd nft
load_state
require_managed_install
SSH_TRANSITION=0; grep -q 'dport 22 ' /etc/nftables.conf 2>/dev/null && SSH_TRANSITION=1; export SSH_TRANSITION
SJ=/usr/local/etc/xray/salamander.json; SU=/etc/systemd/system/xray-salamander.service
if [ "$MODE" = --status ]; then
  echo "SALAMANDER_PORT=${SALAMANDER_PORT:-未设} SALAMANDER_ENABLE=${SALAMANDER_ENABLE:-0} 密码=$([ -n "${SALAMANDER_PASSWORD:-}" ] && echo 已生成 || echo 无)"
  echo "xray-salamander: $(systemctl is-active xray-salamander 2>/dev/null || true) / $(unit_enabled_state xray-salamander)"
  if [ -n "${SALAMANDER_PORT:-}" ]; then
    ss -Hlun "sport = :$SALAMANDER_PORT" | grep -q . && echo "UDP $SALAMANDER_PORT: 有监听" || echo "UDP $SALAMANDER_PORT: 无监听"
    nft list table inet skyline 2>/dev/null | grep -q "udp dport $SALAMANDER_PORT accept" && echo "nft: 已放行" || echo "nft: 未放行"
  fi
  exit 0
fi
case "$MODE" in
  --prepare) SALAMANDER_PORT=${W_P:-${SALAMANDER_PORT:-20443}}; SALAMANDER_ENABLE=0;;
  --enable)  [ -n "${SALAMANDER_PORT:-}" ] && [ -n "${SALAMANDER_PASSWORD:-}" ] || die "尚未准备冷备（先 --prepare）"; [ -z "$W_P" ] || die "--port 只用于 --prepare";;
  --disable) [ -n "${SALAMANDER_PORT:-}" ] || die "未配置 SALAMANDER_PORT";;
esac
[ -n "${SALAMANDER_PASSWORD:-}" ] || SALAMANDER_PASSWORD=$(rand_hex 20)
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
# nft 漂移保护：按“当前” state 渲染的 nftables.conf 必须与线上一致，否则拒绝（避免把别处的手工改动一并覆盖）
OLD_EN=${SALAMANDER_ENABLE:-0}
resolve_params
CUR_EN=$OLD_EN; [ "$MODE" = --prepare ] && CUR_EN=$(grep -q "udp dport ${SALAMANDER_PORT} accept" /etc/nftables.conf && echo 1 || echo 0)
WANT_EN=$OLD_EN; case "$MODE" in --enable) WANT_EN=1;; --disable|--prepare) WANT_EN=0;; esac
SALAMANDER_ENABLE=$CUR_EN render_nftables > "$T/nft.cur"
SALAMANDER_ENABLE=$WANT_EN render_nftables > "$T/nft.new"
if ! cmp -s "$T/nft.cur" /etc/nftables.conf; then
  diff -u /etc/nftables.conf "$T/nft.cur" | grep -E '^[-+][^-+]' | head -20 >&2 || true
  die "线上 /etc/nftables.conf 与工具包渲染不一致（见上），拒绝改动；先跑 verify-skyline.sh 查漂移"
fi
nft -c -f "$T/nft.new" || die "nft -c 失败（未改动线上）"
render_salamander_config > "$T/s.json"
render_tpl "$TPL_DIR/xray-salamander.service.tpl" > "$T/xray-salamander.service"
cp "$T/s.json" "$T/s-test.json"; xray run -test -config "$T/s-test.json" >"$T/xt" 2>&1 || { tail -5 "$T/xt" >&2; die "xray -test (salamander) 失败（未改动线上）"; }
B="/root/skyline-backup-salamander-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"; cp -a "$SECRETS_FILE" "$B/secrets" 2>/dev/null || true; cp -a /etc/nftables.conf "$B/nftables.conf"
[ -e "$SJ" ] && cp -a "$SJ" "$B/"; [ -e "$SU" ] && cp -a "$SU" "$B/"
log "备份: $B"
rollback() {
  warn "回滚: $*"
  systemctl disable --now xray-salamander >/dev/null 2>&1 || true
  install -m 644 "$B/nftables.conf" /etc/nftables.conf; nft -f /etc/nftables.conf || true
  if [ -e "$B/salamander.json" ]; then install -m 640 -o root -g xray "$B/salamander.json" "$SJ"; fi
  install -m 600 "$B/state.env" "$STATE_FILE"; [ -e "$B/secrets" ] && install -m 600 "$B/secrets" "$SECRETS_FILE"
  if [ "$OLD_EN" = 1 ]; then systemctl enable --now xray-salamander >/dev/null 2>&1 || true; fi
  die "$*（已回滚，备份 $B）"
}
chown -R xray:xray /var/log/xray 2>/dev/null || true
install -m 640 -o root -g xray "$T/s.json" "$SJ"
install -m 644 "$T/xray-salamander.service" "$SU"; systemctl daemon-reload
ssh_ok() { nft list table inet skyline | grep -q "tcp dport $SSH_PORT ct state new accept"; }
if [ "$WANT_EN" = 1 ]; then
  systemctl enable xray-salamander >/dev/null 2>&1; systemctl restart xray-salamander; sleep 2
  systemctl is-active --quiet xray-salamander || rollback "xray-salamander 启动失败"
  ss -Hlun "sport = :$SALAMANDER_PORT" | grep -q . || rollback "xray-salamander 未监听 UDP $SALAMANDER_PORT"
  install -m 644 "$T/nft.new" /etc/nftables.conf; nft -f /etc/nftables.conf || rollback "nft -f 失败"
  ssh_ok || rollback "nft 加载后找不到 SSH 放行规则"
  nft list table inet skyline | grep -q "udp dport $SALAMANDER_PORT accept" || rollback "nft 未放行 UDP $SALAMANDER_PORT"
else
  systemctl disable --now xray-salamander >/dev/null 2>&1 || true
  if ! cmp -s "$T/nft.new" /etc/nftables.conf; then
    install -m 644 "$T/nft.new" /etc/nftables.conf; nft -f /etc/nftables.conf || rollback "nft -f 失败"
    ssh_ok || rollback "nft 加载后找不到 SSH 放行规则"
  fi
  ! systemctl is-active --quiet xray-salamander || rollback "xray-salamander 仍在运行"
fi
SALAMANDER_ENABLE=$WANT_EN; save_state
systemctl is-active --quiet xray || warn "主 xray 不是 active（本工具未触碰主 xray）"
if [ "$WANT_EN" = 1 ]; then log "Salamander 冷备已启用：UDP $SALAMANDER_PORT（停用: $0 --disable）"
else log "Salamander 冷备已就绪但未启用：UDP $SALAMANDER_PORT 未放行、服务 disabled（启用: $0 --enable）"; fi
log "客户端：在本地用 gen-clients.sh 重新生成，会多出 <Provider>-hy2-salamander.yaml / .json / .txt（标 STANDBY）"
