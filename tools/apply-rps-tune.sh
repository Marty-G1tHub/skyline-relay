#!/usr/bin/env bash
# 网卡多核 RPS 软中断收包与 netdev_budget 调优（RPS_TUNE）单独开关。
# 只在「多 vCPU 且默认路由网卡 RX 队列数少于 vCPU 数」时把 RX 软中断分摊到全部在线 CPU（单核或硬件多队列 RSS 自动跳过），
# 并通过 99-skyline-rps.conf 把 rps_sock_flow_entries=32768 / netdev_budget=600 / netdev_budget_usecs=4000 持久化；
# 实现：systemd oneshot skyline-rps.service（After=network-online，RemainAfterExit，ExecStop 归零；禁用时恢复 rps-tune.orig 原值或内核默认）。不重启任何代理服务、不动 sshd/nftables。
# 用法（在 VPS 上以 root 运行）：
#   tools/apply-rps-tune.sh [--check]       显示当前 RX 队列 rps_cpus / rps_flow_cnt、sysctl、softnet_stat 与 UDP 错误计数（只读，默认）
#   tools/apply-rps-tune.sh --apply         启用 RPS_TUNE=1（写 99-skyline-rps.conf + skyline-rps.service）；先备份，失败自动回滚
#   tools/apply-rps-tune.sh --disable       停用并恢复原 sysctl 值与 rps_cpus=0（RPS_TUNE=0；兼容别名 --revert）
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--check
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=--check; shift;;
    --apply) MODE=--apply; shift;;
    --disable|--revert) MODE=--disable; shift;;
    -h|--help) sed -n '2,9p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ "$(id -u)" -eq 0 ] || die "需要 root"
need_cmd ip
show() {
  local cpus devs d q cur_mask cur_flow k v idx c1 c2 c3 _rest
  cpus=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
  echo "== CPU 核心数: $cpus"
  devs=$( { ip -4 route show default; ip -6 route show default; } 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
  if [ -n "$devs" ]; then
    for d in $devs; do
      echo "== 网卡 $d 的 RX 队列 RPS:"
      local any=0
      for q in /sys/class/net/"$d"/queues/rx-*; do
        [ -f "$q/rps_cpus" ] || continue
        any=1
        cur_mask=$(tr -d '[:space:]' < "$q/rps_cpus" 2>/dev/null || echo "?")
        cur_flow="na"; [ -f "$q/rps_flow_cnt" ] && cur_flow=$(tr -d '[:space:]' < "$q/rps_flow_cnt" 2>/dev/null || echo "?")
        echo "   $(basename "$q"): rps_cpus=$cur_mask rps_flow_cnt=$cur_flow"
      done
      [ "$any" = 1 ] || echo "   无 rx-* RPS 队列"
    done
  else
    echo "== 无默认路由网卡"
  fi
  echo "== RPS sysctl:"
  for k in $RPS_TUNE_KEYS; do
    v=$(sysctl -n "$k" 2>/dev/null || echo "?")
    echo "   $k=$v"
  done
  if [ -r /proc/net/softnet_stat ]; then
    echo "== softnet_stat:"
    idx=0
    while read -r c1 c2 c3 _rest; do
      if [[ "$c1" =~ ^[0-9a-fA-F]+$ ]] && [[ "$c2" =~ ^[0-9a-fA-F]+$ ]] && [[ "$c3" =~ ^[0-9a-fA-F]+$ ]]; then
        printf '   cpu%d: processed=%u dropped=%u time_squeeze=%u\n' "$idx" "0x$c1" "0x$c2" "0x$c3"
      fi
      idx=$((idx + 1))
    done < /proc/net/softnet_stat
  fi
  echo "== UDP snmp:"
  awk '/^Udp:/{if(!h){split($0,k);h=1}else{split($0,v); for(i=2;i<=NF;i++) if(k[i]~/SndbufErrors|RcvbufErrors|InErrors/) printf "   Udp %s=%s\n", k[i], v[i]}}' /proc/net/snmp 2>/dev/null || true
}
load_state
require_managed_install
if [ "$MODE" = --check ]; then
  show
  echo "== state.env RPS_TUNE=${RPS_TUNE:-0}；skyline-rps.service: $(unit_enabled_state skyline-rps)"
  exit 0
fi
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
B="/root/skyline-backup-rpstune-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"
for f in /etc/sysctl.d/99-skyline-rps.conf /usr/local/sbin/skyline-rps.sh /etc/systemd/system/skyline-rps.service "$SKYLINE_DIR/rps-tune.orig"; do
  [ -e "$f" ] && cp -a "$f" "$B/"
done
show > "$B/rps-before.txt" 2>&1 || true
log "备份: $B"
if [ "$MODE" = --disable ]; then
  rps_tune_remove
  RPS_TUNE=0; resolve_params; save_state
  log "已停用 skyline-rps，RPS 已归零并恢复原 sysctl（RPS_TUNE=0 写入 state.env）"; show; exit 0
fi
RPS_TUNE=1
resolve_params
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/etc/sysctl.d" "$T/usr/local/sbin" "$T/etc/systemd/system"
render_tpl "$TPL_DIR/sysctl-99-skyline-rps.conf.tpl" > "$T/etc/sysctl.d/99-skyline-rps.conf"
render_tpl "$TPL_DIR/skyline-rps.sh.tpl"             > "$T/usr/local/sbin/skyline-rps.sh"
render_tpl "$TPL_DIR/skyline-rps.service.tpl"        > "$T/etc/systemd/system/skyline-rps.service"
bash -n "$T/usr/local/sbin/skyline-rps.sh" || die "渲染出的脚本语法错误（未改动线上）"
if rps_tune_install "$T" && /usr/local/sbin/skyline-rps.sh status >"$T/st" 2>&1; then
  save_state
  log "RPS_TUNE=1 已生效（开机自动应用；RPS_TUNE 写入 state.env）"; sed 's/^/   /' "$T/st"
else
  warn "应用失败，回滚"; sed 's/^/   /' "$T/st" 2>/dev/null || true
  rps_tune_remove
  if [ -e "$B/rps-tune.orig" ]; then cp -a "$B/rps-tune.orig" "$SKYLINE_DIR/rps-tune.orig"; chmod 600 "$SKYLINE_DIR/rps-tune.orig"; fi
  if [ -e "$B/99-skyline-rps.conf" ]; then install -m 644 "$B/99-skyline-rps.conf" /etc/sysctl.d/99-skyline-rps.conf; sysctl -p /etc/sysctl.d/99-skyline-rps.conf >/dev/null 2>&1 || true; fi
  if [ -e "$B/skyline-rps.sh" ]; then install -m 700 "$B/skyline-rps.sh" /usr/local/sbin/skyline-rps.sh; fi
  if [ -e "$B/skyline-rps.service" ]; then install -m 644 "$B/skyline-rps.service" /etc/systemd/system/skyline-rps.service; systemctl daemon-reload; systemctl enable --now skyline-rps.service >/dev/null 2>&1 || true; fi
  cp -a "$B/state.env" "$STATE_FILE"; chmod 600 "$STATE_FILE"
  die "RPS 调优失败，已回滚（备份 $B）"
fi
