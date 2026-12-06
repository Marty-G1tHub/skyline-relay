#!/usr/bin/env bash
# HY2 + Salamander 冷备（SALAMANDER_PORT / SALAMANDER_ENABLE）单独开关。
# 冷备 = 主 sing-box 进程（skyline-box）中的额外 HY2 入站 hy2-salamander（finalmask salamander 混淆），
#        跑在独立 UDP 端口；主 HY2 443 / 备用端口 / 跳跃段仍由同一进程承载。启用或关闭需短暂重启 skyline-box。
# 默认 OFF：--prepare 只保存端口与混淆密码（不写入入站，nft 不放行），主节点被 QoS/封锁时再 --enable。
# 用法（VPS 上 root）：
#   tools/salamander.sh [--status]              当前状态（只读，默认）
#   tools/salamander.sh --prepare [--port N]    准备冷备（默认端口 = state.env 的 SALAMANDER_PORT，未设则 20443）；生成混淆密码；不启用
#   tools/salamander.sh --enable                写入冷备入站并按需重启 skyline-box + nft 放行该 UDP 端口（先校验 nft 无漂移、nft -c、备份；失败自动回滚）
#   tools/salamander.sh --disable               移除冷备入站并撤销 nft 放行（保留端口与密码，随时可再 --enable；配置未变跳过重启）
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
need_cmd jq; need_cmd sing-box; need_cmd nft
load_state
require_managed_install
SSH_TRANSITION=0; grep -q 'dport 22 ' /etc/nftables.conf 2>/dev/null && SSH_TRANSITION=1; export SSH_TRANSITION
SC=/usr/local/etc/sing-box/config.json
if [ "$MODE" = --status ]; then
  echo "SALAMANDER_PORT=${SALAMANDER_PORT:-未设} SALAMANDER_ENABLE=${SALAMANDER_ENABLE:-0} 密码=$([ -n "${SALAMANDER_PASSWORD:-}" ] && echo 已生成 || echo 无)"
  echo "skyline-box: $(systemctl is-active skyline-box 2>/dev/null || true) / $(unit_enabled_state skyline-box)"
  if [ -r "$SC" ]; then
    jq -e '[.inbounds[]|select(.tag=="hy2-salamander")]|length==1' "$SC" >/dev/null 2>&1 && echo "主配置: 已含 hy2-salamander 入站" || echo "主配置: 无 hy2-salamander 入站"
  fi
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
# --prepare 把 ENABLE 先置 0；此处用文件里读到的旧值做漂移对照
if [ "$MODE" = --prepare ]; then OLD_EN=$(grep -q "udp dport ${SALAMANDER_PORT} accept" /etc/nftables.conf && echo 1 || echo 0); fi
resolve_params
CUR_EN=$OLD_EN
WANT_EN=$OLD_EN; case "$MODE" in --enable) WANT_EN=1;; --disable|--prepare) WANT_EN=0;; esac
SALAMANDER_ENABLE=$CUR_EN render_nftables > "$T/nft.cur"
SALAMANDER_ENABLE=$WANT_EN render_nftables > "$T/nft.new"
if ! cmp -s "$T/nft.cur" /etc/nftables.conf; then
  diff -u /etc/nftables.conf "$T/nft.cur" | grep -E '^[-+][^-+]' | head -20 >&2 || true
  die "线上 /etc/nftables.conf 与工具包渲染不一致（见上），拒绝改动；先跑 verify-skyline.sh 查漂移"
fi
nft -c -f "$T/nft.new" || die "nft -c 失败（未改动线上）"
SALAMANDER_ENABLE=$WANT_EN
render_singbox_config > "$T/sb.json"
sing-box check -c "$T/sb.json" >"$T/ck.out" 2>&1 || { tail -5 "$T/ck.out" >&2; die "sing-box check 失败（未改动线上）"; }
if grep -qi deprecated "$T/ck.out"; then cat "$T/ck.out" >&2; die "sing-box 配置含 deprecated 警告（未改动线上）"; fi
B="/root/skyline-backup-salamander-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"; cp -a "$SECRETS_FILE" "$B/secrets" 2>/dev/null || true; cp -a /etc/nftables.conf "$B/nftables.conf"
[ -e "$SC" ] && cp -a "$SC" "$B/sing-box-config.json"
log "备份: $B"
rollback() {
  warn "回滚: $*"
  [ -e "$B/sing-box-config.json" ] && install -m 640 -o root -g xray "$B/sing-box-config.json" "$SC"
  install -m 644 "$B/nftables.conf" /etc/nftables.conf; nft -f /etc/nftables.conf || true
  install -m 600 "$B/state.env" "$STATE_FILE"; [ -e "$B/secrets" ] && install -m 600 "$B/secrets" "$SECRETS_FILE"
  systemctl restart skyline-box >/dev/null 2>&1 || true
  die "$*（已回滚，备份 $B）"
}
chown -R xray:xray /var/log/skyline 2>/dev/null || true
ssh_ok() { nft list table inet skyline | grep -q "tcp dport $SSH_PORT ct state new accept"; }
NEED_RESTART=0
if [ ! -f "$SC" ] || ! cmp -s "$T/sb.json" "$SC"; then
  install -m 640 -o root -g xray "$T/sb.json" "$SC"
  NEED_RESTART=1
fi
if ! systemctl is-active --quiet skyline-box; then
  NEED_RESTART=1
fi
if [ "$NEED_RESTART" = 1 ]; then
  systemctl restart skyline-box; sleep 2
  systemctl is-active --quiet skyline-box || rollback "skyline-box 启动失败"
else
  log "主配置未变化且 skyline-box 运行中，跳过重启（不中断现有连接）"
fi
if [ "$WANT_EN" = 1 ]; then
  ss -Hlun "sport = :$SALAMANDER_PORT" | grep -q . || rollback "hy2-salamander 未监听 UDP $SALAMANDER_PORT"
  install -m 644 "$T/nft.new" /etc/nftables.conf; nft -f /etc/nftables.conf || rollback "nft -f 失败"
  ssh_ok || rollback "nft 加载后找不到 SSH 放行规则"
  nft list table inet skyline | grep -q "udp dport $SALAMANDER_PORT accept" || rollback "nft 未放行 UDP $SALAMANDER_PORT"
else
  if ! cmp -s "$T/nft.new" /etc/nftables.conf; then
    install -m 644 "$T/nft.new" /etc/nftables.conf; nft -f /etc/nftables.conf || rollback "nft -f 失败"
    ssh_ok || rollback "nft 加载后找不到 SSH 放行规则"
  fi
fi
SALAMANDER_ENABLE=$WANT_EN; save_state
systemctl is-active --quiet skyline-box || warn "skyline-box 不是 active"
if [ "$WANT_EN" = 1 ]; then log "Salamander 冷备已启用：UDP $SALAMANDER_PORT（停用: $0 --disable）"
else log "Salamander 冷备已就绪但未启用：UDP $SALAMANDER_PORT 未放行（启用: $0 --enable）"; fi
log "客户端：在本地用 gen-clients.sh 重新生成，会多出 <Provider>-hy2-salamander.yaml / .json / .txt（标 STANDBY）"
