#!/usr/bin/env bash
# 每晚回程监测（ROUTE_MONITOR）单独开关：nexttrace（官方 release，sha256 钉死在 config/versions.env）+ ping，
# 每晚 MONITOR_CALENDAR（默认 21:00 北京时间，晚高峰）对 MONITOR_TARGETS 跑一次；低负载（Nice 10 + idle IO + flock 防重入）。
# 日志：/root/skyline/monitor/<北京日期>.log（600）+ summary.tsv（时间 目标 发送 丢包 min/avg/max/mdev 跳数）；保留 MONITOR_KEEP_DAYS（默认 30）天。
# 目标请用稳定的运营商骨干 / 公共 DNS IP（例如你所在城市联通的 DNS），不要用家宽 IP。目标只写入 VPS 的 state.env。
# 用法（VPS 上 root）：
#   tools/route-monitor.sh [--status]                         timer 状态、下次运行、最近摘要（只读，默认）
#   tools/route-monitor.sh --enable --targets A[,B] [--calendar "*-*-* 21:00:00 Asia/Shanghai"] [--keep 30]
#        [--geoip 0|1]（0 = nexttrace -d disable-geoip，不把跳点/目标发给在线 GeoIP API）[--random-delay 秒]（timer 随机延迟，推荐 1800）
#   tools/route-monitor.sh --run-now                          立即后台跑一次（journalctl -u skyline-route-monitor 看进度）
#   tools/route-monitor.sh --disable                          停用并删除 timer/脚本（日志与 nexttrace 二进制保留）
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--status; W_T=""; W_C=""; W_K=""; W_G=""; W_R=""
while [ $# -gt 0 ]; do
  case "$1" in
    --status|--enable|--disable|--run-now) MODE="$1"; shift;;
    --targets) W_T="$2"; shift 2;;
    --calendar) W_C="$2"; shift 2;;
    --keep) W_K="$2"; shift 2;;
    --geoip) W_G="$2"; shift 2;;
    --random-delay) W_R="$2"; shift 2;;
    -h|--help) sed -n '2,11p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ "$(id -u)" -eq 0 ] || die "需要 root"
load_state
require_managed_install
MD="$SKYLINE_DIR/monitor"
UNITS="/etc/systemd/system/skyline-route-monitor.service /etc/systemd/system/skyline-route-monitor.timer"
case "$MODE" in
  --status)
    echo "ROUTE_MONITOR=${ROUTE_MONITOR:-0} 目标数=$(tr ',' '\n' <<<"${MONITOR_TARGETS:-}" | grep -c . || true) 日历=${MONITOR_CALENDAR:-默认} 保留=${MONITOR_KEEP_DAYS:-30}天"
    systemctl list-timers skyline-route-monitor.timer --no-pager 2>/dev/null | head -3 || true
    if [ -s "$MD/summary.tsv" ]; then echo "== 最近摘要 ($MD/summary.tsv):"; tail -n 6 "$MD/summary.tsv" | column -t -s $'\t'; fi
    du -sh "$MD" 2>/dev/null || true; exit 0;;
  --run-now)
    [ -x /usr/local/sbin/skyline-route-monitor.sh ] || die "未启用（先 --enable）"
    systemctl start --no-block skyline-route-monitor.service; log "已在后台启动；进度: journalctl -u skyline-route-monitor -f；结果: $MD/"; exit 0;;
esac
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
B="/root/skyline-backup-routemon-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"
for f in /usr/local/sbin/skyline-route-monitor.sh $UNITS; do [ -e "$f" ] && cp -a "$f" "$B/"; done
log "备份: $B"
if [ "$MODE" = --disable ]; then
  systemctl disable --now skyline-route-monitor.timer >/dev/null 2>&1 || true
  rm -f /usr/local/sbin/skyline-route-monitor.sh $UNITS; systemctl daemon-reload
  ROUTE_MONITOR=0; resolve_params; save_state
  log "回程监测已停用（日志保留在 $MD）"; exit 0
fi
ROUTE_MONITOR=1
[ -n "$W_T" ] && MONITOR_TARGETS="$W_T"
[ -n "$W_C" ] && MONITOR_CALENDAR="$W_C"
[ -n "$W_K" ] && MONITOR_KEEP_DAYS="$W_K"
[ -n "$W_G" ] && MONITOR_GEOIP="$W_G"
[ -n "$W_R" ] && MONITOR_RANDOM_DELAY="$W_R"
resolve_params
systemd-analyze calendar "$MONITOR_CALENDAR" >/dev/null 2>&1 || die "systemd 不认 MONITOR_CALENDAR: $MONITOR_CALENDAR"
need_cmd ping; need_cmd flock
nexttrace_install
log "nexttrace $NEXTTRACE_VERSION 已安装（sha256 校验通过）"
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
render_route_monitor "$T/skyline-route-monitor.sh" "$T"
bash -n "$T/skyline-route-monitor.sh" || die "渲染出的脚本语法错误（未改动线上）"
install -m 700 "$T/skyline-route-monitor.sh" /usr/local/sbin/skyline-route-monitor.sh
install -m 644 "$T/skyline-route-monitor.service" "$T/skyline-route-monitor.timer" /etc/systemd/system/
install -d -m 700 "$MD"
systemctl daemon-reload
if ! systemctl enable --now skyline-route-monitor.timer >/dev/null 2>&1 || ! systemctl is-active --quiet skyline-route-monitor.timer; then
  systemctl disable --now skyline-route-monitor.timer >/dev/null 2>&1 || true; rm -f /usr/local/sbin/skyline-route-monitor.sh $UNITS
  [ -e "$B/skyline-route-monitor.sh" ] && install -m 700 "$B/skyline-route-monitor.sh" /usr/local/sbin/
  for f in skyline-route-monitor.service skyline-route-monitor.timer; do [ -e "$B/$f" ] && install -m 644 "$B/$f" /etc/systemd/system/; done
  systemctl daemon-reload; [ -e /etc/systemd/system/skyline-route-monitor.timer ] && systemctl enable --now skyline-route-monitor.timer >/dev/null 2>&1 || true
  die "timer 启用失败，已回滚（备份 $B）"
fi
save_state
log "回程监测已启用：$MONITOR_CALENDAR；下次 $(systemctl show skyline-route-monitor.timer -p NextElapseUSecRealtime --value)；日志 $MD（保留 $MONITOR_KEEP_DAYS 天）"
