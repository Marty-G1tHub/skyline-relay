#!/usr/bin/env bash
# fq flow_limit 调优（FQ_FLOW_LIMIT）单独开关。内核 fq 默认每流 100 包，HY2(QUIC/UDP) 单流突发会被 fq 丢包
# （tc -s qdisc 的 flows_plimit 增长，同时 /proc/net/snmp Udp SndbufErrors 增长）；调到 1000 后单流可多排队，消除这类本机丢包。
# 实现：systemd oneshot edge-fq-tune.service（After=network-online，开机/网卡重建后重设；ExecStop 恢复 100）。不重启任何代理服务。
# 用法（在 VPS 上以 root 运行）：
#   tools/apply-fq-tune.sh [--check]       显示当前 fq flow_limit、flows_plimit 累计、UDP SndbufErrors（只读，默认）
#   tools/apply-fq-tune.sh --apply [N]     启用并调到 N（默认 state.env 的 FQ_FLOW_LIMIT，未设则 1000）；先备份，失败自动回滚
#   tools/apply-fq-tune.sh --disable       停用并恢复内核默认 100（FQ_FLOW_LIMIT=0）
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--check; N=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=--check; shift;;
    --apply) MODE=--apply; shift; if [ $# -gt 0 ] && [[ "$1" =~ ^[0-9]+$ ]]; then N="$1"; shift; fi;;
    --disable|--revert) MODE=--disable; shift;;
    -h|--help) sed -n '2,9p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ "$(id -u)" -eq 0 ] || die "需要 root"
need_cmd tc
show() {
  local d; d=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  echo "== 网卡 $d 的 qdisc:"; tc -s qdisc show dev "$d" | awk '/^qdisc/{q=$0} /flows_plimit/{for(i=1;i<NF;i++) if($i=="flows_plimit") print "   " q " | flows_plimit " $(i+1)} /^qdisc (mq|noqueue|fq_codel)/{print "   " $0}' | sed -E 's/ (quantum|initial_quantum|refill_delay|timer_slack|horizon|low_rate_threshold|ce_threshold)[^ ]* [^ ]*//g'
  awk '/^Udp:/{if(!h){split($0,k);h=1}else{split($0,v); for(i=2;i<=NF;i++) if(k[i]~/SndbufErrors|RcvbufErrors|InErrors/) printf "   Udp %s=%s\n", k[i], v[i]}}' /proc/net/snmp
}
load_state
if [ "$MODE" = --check ]; then
  show
  echo "== state.env FQ_FLOW_LIMIT=${FQ_FLOW_LIMIT:-0}；edge-fq-tune.service: $(systemctl is-enabled edge-fq-tune 2>/dev/null || echo 未安装)"
  exit 0
fi
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
B="/root/edge-backup-fqtune-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"
for f in /usr/local/sbin/edge-fq-tune.sh /etc/systemd/system/edge-fq-tune.service; do [ -e "$f" ] && cp -a "$f" "$B/"; done
tc -s qdisc show > "$B/tc-qdisc-before.txt" 2>&1 || true
log "备份: $B"
if [ "$MODE" = --disable ]; then
  fq_tune_remove
  FQ_FLOW_LIMIT=0; resolve_params; save_state
  log "已停用 edge-fq-tune，fq flow_limit 已恢复 100（FQ_FLOW_LIMIT=0 写入 state.env）"; show; exit 0
fi
FQ_FLOW_LIMIT=${N:-${FQ_FLOW_LIMIT:-0}}; [ "$FQ_FLOW_LIMIT" != 0 ] || FQ_FLOW_LIMIT=1000
resolve_params
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/usr/local/sbin" "$T/etc/systemd/system"
render_tpl "$TPL_DIR/edge-fq-tune.sh.tpl"      > "$T/usr/local/sbin/edge-fq-tune.sh"
render_tpl "$TPL_DIR/edge-fq-tune.service.tpl" > "$T/etc/systemd/system/edge-fq-tune.service"
bash -n "$T/usr/local/sbin/edge-fq-tune.sh" || die "渲染出的脚本语法错误（未改动线上）"
if fq_tune_install "$T" && /usr/local/sbin/edge-fq-tune.sh status >"$T/st" 2>&1; then
  save_state
  log "fq flow_limit 已调到 $FQ_FLOW_LIMIT（开机自动重设；FQ_FLOW_LIMIT 写入 state.env）"; sed 's/^/   /' "$T/st"
else
  warn "应用失败，回滚"; sed 's/^/   /' "$T/st" 2>/dev/null || true
  fq_tune_remove
  if [ -e "$B/edge-fq-tune.service" ]; then install -m 700 "$B/edge-fq-tune.sh" /usr/local/sbin/edge-fq-tune.sh; install -m 644 "$B/edge-fq-tune.service" /etc/systemd/system/edge-fq-tune.service; systemctl daemon-reload; systemctl enable --now edge-fq-tune >/dev/null 2>&1 || true; fi
  die "fq 调优失败，已回滚（备份 $B）"
fi
