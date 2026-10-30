#!/bin/bash
# skyline-relay: 每晚回程监测（ROUTE_MONITOR）。由工具包渲染，勿手改。
# 对每个目标: nexttrace 路由表(3 次/跳) + nexttrace MTR 报告(20 次/跳) + ping 60 次(0.5s 间隔)；末尾记 fq flows_plimit / UDP 错误计数快照。
# 日志: /root/edge/monitor/<日期>.log（600）+ summary.tsv（每目标每次一行）；保留 @@MONITOR_KEEP_DAYS@@ 天。
set -u
TARGETS="@@MONITOR_TARGETS_SP@@"
KEEP=@@MONITOR_KEEP_DAYS@@
DIR=/root/edge/monitor
NT=/usr/local/bin/nexttrace
umask 077
mkdir -p "$DIR"; chmod 700 "$DIR"
day=$(TZ=Asia/Shanghai date +%F)
LOG="$DIR/$day.log"; SUM="$DIR/summary.tsv"
[ -e "$SUM" ] || printf 'time_cst\ttarget\tsent\tloss_pct\tmin_ms\tavg_ms\tmax_ms\tmdev_ms\thops\n' > "$SUM"
exec 9>/run/edge-route-monitor.lock; flock -n 9 || { echo "already running" >&2; exit 0; }
for t in $TARGETS; do
  ts=$(TZ=Asia/Shanghai date '+%F %T')
  {
    echo "===== $ts CST  target=$t"
    echo "----- nexttrace (table, 3 probes/hop)"
    timeout 240 "$NT" -4 -C -g en --table -q 3 "$t" 2>&1 | tee "$DIR/.last-trace"
    echo "----- nexttrace MTR report (20 probes/hop)"
    timeout 400 "$NT" -4 -C -g en -r -q 20 "$t" 2>&1
    echo "----- ping -c 60 -i 0.5"
    timeout 60 ping -4 -n -c 60 -i 0.5 -q "$t" 2>&1 | tee "$DIR/.last-ping"
    echo
  } >> "$LOG" 2>&1
  sent=$(awk '/packets transmitted/ {print $1}' "$DIR/.last-ping"); loss=$(grep -oE '[0-9.]+% packet loss' "$DIR/.last-ping" | cut -d% -f1)
  rtt=$(awk -F'= ' '/^(rtt|round-trip)/ {split($2,a,"/"); sub(/ ms/,"",a[4]); print a[1]"\t"a[2]"\t"a[3]"\t"a[4]}' "$DIR/.last-ping")
  hops=$(grep -cE '^[│| ]*[0-9]+[ │|]' "$DIR/.last-trace" 2>/dev/null)
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ts" "$t" "${sent:-0}" "${loss:-100}" "${rtt:-$'-\t-\t-\t-'}" "${hops:-0}" >> "$SUM"
done
# 计数器快照（对比 fq flow_limit 调优前后：flows_plimit 与 UDP SndbufErrors 应基本不再增长）
{
  echo "===== $(TZ=Asia/Shanghai date '+%F %T') CST  counters"
  for dev in $(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | sort -u); do
    tc -s qdisc show dev "$dev" | awk -v d="$dev" '/^qdisc fq /{fl=""; for(i=1;i<NF;i++) if($i=="flow_limit") fl=$(i+1)} /flows_plimit/{for(i=1;i<NF;i++) if($i=="flows_plimit") s+=$(i+1)} END{print d" fq flow_limit="fl" flows_plimit(total)="s+0}'
  done
  nstat -az UdpSndbufErrors UdpRcvbufErrors UdpInErrors 2>/dev/null | awk 'NR>1 && /^Udp/ {printf "%s=%s ", $1, $2} END{print ""}'
  echo
} >> "$LOG" 2>&1
rm -f "$DIR/.last-trace" "$DIR/.last-ping"
chmod 600 "$LOG" "$SUM"
# 轮转: 删除超过保留天数的日志；summary.tsv 只留最近 KEEP*8 行
find "$DIR" -maxdepth 1 -type f -name '20??-??-??.log' -mtime +"$KEEP" -delete
n=$(wc -l < "$SUM"); max=$((KEEP*8+1))
if [ "$n" -gt "$max" ]; then { head -1 "$SUM"; tail -n $((max-1)) "$SUM"; } > "$SUM.tmp" && mv "$SUM.tmp" "$SUM" && chmod 600 "$SUM"; fi
exit 0
