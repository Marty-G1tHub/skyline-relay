#!/bin/bash
# skyline-relay: fq flow_limit 调优（FQ_FLOW_LIMIT）。由工具包渲染，勿手改。
# 默认路由网卡上的每个 fq qdisc（mq 的子队列或根 fq）把 flow_limit 调到 @@FQ_FLOW_LIMIT@@（内核默认 100p）。
# 只改 flow_limit，其余 fq 参数保持不变（tc qdisc replace 并带上当前参数；内核自建的 mq 0: 先改为句柄 1:）。非 fq 的队列跳过。幂等。
# 用法: skyline-fq-tune.sh [apply|status|reset]    reset = 恢复 100
set -u
LIMIT=@@FQ_FLOW_LIMIT@@
mode=${1:-apply}
case "$mode" in apply|status) ;; reset) LIMIT=100;; *) echo "usage: $0 [apply|status|reset]" >&2; exit 2;; esac
devs=$( { ip -4 route show default; ip -6 route show default; } 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
[ -n "$devs" ] || { echo "skyline-fq-tune: no default-route device" >&2; exit 0; }
rc=0
fqline() { tc qdisc show dev "$1" | awk -v w="$2" -v p="$3" '$2=="fq" && $4==w && (w=="root" || $5==p)' | head -1; }
for dev in $devs; do
  if [ "$mode" != status ] && tc qdisc show dev "$dev" | grep -q '^qdisc mq 0: root' \
     && tc qdisc show dev "$dev" | grep '^qdisc fq ' | grep -qv "flow_limit ${LIMIT}p"; then
    # 内核自动建的 mq 根句柄是 0:，其子队列（parent :N）无法被 tc 定位（Failed to find specified qdisc）。
    # 先给 mq 一个显式句柄 1:（子队列按 default_qdisc 重建为 fq，统计清零，瞬时、不断连接），再逐个替换子队列。
    if tc qdisc replace dev "$dev" root handle 1: mq; then echo "skyline-fq-tune: $dev root mq 0: -> 1:"
    else echo "skyline-fq-tune: FAILED $dev root mq handle" >&2; rc=1; continue; fi
  fi
  while read -r _ kind _ where par _; do
    [ "$kind" = fq ] || continue
    if [ "$where" = root ]; then spec=(root); else spec=(parent "$par"); fi
    line=$(fqline "$dev" "$where" "$par")
    cur=$(echo "$line" | awk '{for(i=1;i<NF;i++) if($i=="flow_limit") {sub(/p$/,"",$(i+1)); print $(i+1); exit}}')
    if [ "$mode" = status ]; then
      echo "$dev ${spec[*]} flow_limit=${cur:-?} want=$LIMIT"
      [ "$cur" = "$LIMIT" ] || rc=1
      continue
    fi
    [ "$cur" = "$LIMIT" ] && continue
    # tc qdisc replace：只换这一个 fq，带上当前 limit/buckets/quantum/initial_quantum/orphan_mask（其余 fq 参数为默认值）。
    # 该子队列统计（flows_plimit 等）随之清零。
    keep=()
    for k in limit buckets quantum initial_quantum orphan_mask; do
      v=$(echo "$line" | awk -v k="$k" '{for(i=1;i<NF;i++) if($i==k) {print $(i+1); exit}}'); v=${v%p}; v=${v%b}
      [[ "$v" =~ ^[0-9]+$ ]] && keep+=("$k" "$v")
    done
    if tc qdisc replace dev "$dev" "${spec[@]}" fq "${keep[@]}" flow_limit "$LIMIT"; then
      echo "skyline-fq-tune: $dev ${spec[*]} flow_limit ${cur:-?} -> $LIMIT"
    else
      echo "skyline-fq-tune: FAILED $dev ${spec[*]}" >&2; rc=1
    fi
  done < <(tc qdisc show dev "$dev")
done
if [ "$mode" = status ]; then tc -s qdisc show dev "$(echo "$devs" | head -1)" | grep -oE 'flows_plimit [0-9]+' | awk '{s+=$2} END {print "flows_plimit(total)=" s+0}'; fi
exit $rc
