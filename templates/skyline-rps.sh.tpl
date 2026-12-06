#!/bin/bash
# skyline-relay: 网卡多核 RPS 软中断收包调优（RPS_TUNE=1）。由工具包渲染，勿手改。
# 只在「多 vCPU 且默认路由网卡 RX 队列数少于 vCPU 数」时把各 RX 队列分摊到全部在线 CPU；
# 单核（cpus<=1）或已具备硬件多队列 RSS（queues>=cpus）的主机自动跳过，避免无益的跨核 IPI 开销。幂等。
# 用法: skyline-rps.sh [apply|status|reset]    reset = rps_cpus/rps_flow_cnt 归 0
set -u

FLOW_TOTAL=32768

# 按 Linux 内核 cpumask 位图格式（每 32 位一组逗号分隔、高位在前）返回前 N 颗 CPU 的十六进制掩码
cpu_mask_hex() {
  local n="${1:-0}"
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ] || { echo 0; return 0; }
  local full=$((n / 32)) rem=$((n % 32)) head="" parts=() i
  if [ "$rem" -gt 0 ]; then
    local top_bits=$((rem % 4)) f_nibbles=$((rem / 4))
    [ "$top_bits" -gt 0 ] && head=$(printf '%x' $(((1 << top_bits) - 1)))
    for ((i = 0; i < f_nibbles; i++)); do head+="f"; done
    parts+=("$head")
  fi
  for ((i = 0; i < full; i++)); do parts+=("ffffffff"); done
  local out=""
  for i in "${!parts[@]}"; do
    [ "$i" -gt 0 ] && out+=","
    out+="${parts[$i]}"
  done
  printf '%s\n' "${out:-0}"
}

# 归一化 sysfs 读回的十六进制 cpumask（去前导零字与高位前导零、低位组补齐 8 位），便于比较
norm_mask() {
  local raw="${1,,}" word out="" started=0
  raw="${raw//[[:space:]]/}"
  [ -n "$raw" ] || { echo 0; return 0; }
  local -a words=()
  IFS=',' read -r -a words <<< "$raw"
  for word in "${words[@]}"; do
    while [[ "$word" == 0?* ]]; do word="${word#0}"; done
    [ -n "$word" ] || word="0"
    if [ "$started" = 0 ]; then
      [ "$word" = "0" ] && continue
      out="$word"
      started=1
    else
      while [ "${#word}" -lt 8 ]; do word="0$word"; done
      out="$out,$word"
    fi
  done
  [ "$started" = 1 ] && printf '%s\n' "$out" || echo 0
}

# 向下取整为不超过 n 的最大 2 的幂。内核写 rps_flow_cnt 时会 roundup_pow_of_two，
# 非 2 的幂队列数下若直接写 32768/qcnt，读回值会大于写入值，status 必败。
pow2_floor() {
  local n="${1:-0}" p=1
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] || { echo 0; return 0; }
  while [ $((p * 2)) -le "$n" ]; do p=$((p * 2)); done
  echo "$p"
}

main() {
  local mode="${1:-apply}"
  case "$mode" in
    apply|status|reset) ;;
    *) echo "usage: $0 [apply|status|reset]" >&2; exit 2;;
  esac

  local cpus devs dev q qcnt want_mask want_flow qname cur_mask cur_flow norm_cur norm_want changed rc=0 q_ok
  cpus=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
  [[ "$cpus" =~ ^[0-9]+$ ]] && [ "$cpus" -ge 1 ] || cpus=1

  devs=$( { ip -4 route show default; ip -6 route show default; } 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
  [ -n "$devs" ] || { echo "skyline-rps: no default-route device" >&2; exit 0; }

  if [ "$cpus" -le 1 ] && [ "$mode" != reset ]; then
    echo "skyline-rps: single vCPU (cpus=$cpus), skip RPS"
    exit 0
  fi

  for dev in $devs; do
    local -a queues=()
    for q in /sys/class/net/"$dev"/queues/rx-*; do
      [ -f "$q/rps_cpus" ] && queues+=("$q")
    done
    qcnt=${#queues[@]}
    if [ "$qcnt" -eq 0 ]; then
      echo "skyline-rps: $dev no rx queues found, skip"
      continue
    fi

    if [ "$mode" = reset ]; then
      for q in "${queues[@]}"; do
        qname=$(basename "$q")
        q_ok=1
        cur_mask=$(tr -d '[:space:]' < "$q/rps_cpus" 2>/dev/null || true)
        norm_cur=$(norm_mask "$cur_mask")
        if [ "$norm_cur" != "0" ]; then
          if ! printf '0\n' > "$q/rps_cpus" 2>/dev/null; then
            echo "skyline-rps: FAILED reset $dev $qname rps_cpus" >&2
            q_ok=0
            rc=1
          fi
        fi
        if [ -f "$q/rps_flow_cnt" ]; then
          cur_flow=$(tr -d '[:space:]' < "$q/rps_flow_cnt" 2>/dev/null || true)
          if [ "${cur_flow:-0}" != "0" ]; then
            if ! printf '0\n' > "$q/rps_flow_cnt" 2>/dev/null; then
              echo "skyline-rps: FAILED reset $dev $qname rps_flow_cnt" >&2
              q_ok=0
              rc=1
            fi
          fi
        fi
        if [ "$q_ok" = 1 ]; then
          echo "skyline-rps: $dev $qname reset to 0"
        fi
      done
      continue
    fi

    if [ "$qcnt" -ge "$cpus" ]; then
      echo "skyline-rps: $dev already multi-queue (rx=$qcnt >= cpus=$cpus), skip RPS"
      continue
    fi

    want_mask=$(cpu_mask_hex "$cpus")
    norm_want=$(norm_mask "$want_mask")
    want_flow=$(pow2_floor $((FLOW_TOTAL / qcnt)))
    [ "$want_flow" -ge 1 ] || want_flow=1

    for q in "${queues[@]}"; do
      qname=$(basename "$q")
      cur_mask=$(tr -d '[:space:]' < "$q/rps_cpus" 2>/dev/null || true)
      norm_cur=$(norm_mask "$cur_mask")
      if [ -f "$q/rps_flow_cnt" ]; then
        cur_flow=$(tr -d '[:space:]' < "$q/rps_flow_cnt" 2>/dev/null || true)
      else
        cur_flow="na"
      fi

      if [ "$mode" = status ]; then
        echo "$dev $qname cpus=$cpus queues=$qcnt rps_cpus=${norm_cur:-?} (want=$want_mask) rps_flow_cnt=${cur_flow:-?} (want=$want_flow)"
        [ "$norm_cur" = "$norm_want" ] || rc=1
        if [ -f "$q/rps_flow_cnt" ] && [ "$cur_flow" != "$want_flow" ]; then rc=1; fi
        continue
      fi

      changed=0
      if [ "$norm_cur" != "$norm_want" ]; then
        if printf '%s\n' "$want_mask" > "$q/rps_cpus" 2>/dev/null; then
          changed=1
        else
          echo "skyline-rps: FAILED $dev $qname rps_cpus -> $want_mask" >&2
          rc=1
        fi
      fi
      if [ -f "$q/rps_flow_cnt" ] && [ "$cur_flow" != "$want_flow" ]; then
        if printf '%s\n' "$want_flow" > "$q/rps_flow_cnt" 2>/dev/null; then
          changed=1
        else
          echo "skyline-rps: FAILED $dev $qname rps_flow_cnt -> $want_flow" >&2
          rc=1
        fi
      fi
      if [ "$changed" = 1 ]; then
        echo "skyline-rps: $dev $qname rps_cpus ${norm_cur:-?} -> $want_mask, rps_flow_cnt ${cur_flow:-?} -> $want_flow"
      else
        echo "skyline-rps: $dev $qname unchanged (rps_cpus=$want_mask rps_flow_cnt=$cur_flow)"
      fi
    done
  done

  if [ "$mode" = status ] && [ -r /proc/net/softnet_stat ]; then
    local idx=0 c1 c2 c3 _rest
    while read -r c1 c2 c3 _rest; do
      if [[ "$c1" =~ ^[0-9a-fA-F]+$ ]] && [[ "$c2" =~ ^[0-9a-fA-F]+$ ]] && [[ "$c3" =~ ^[0-9a-fA-F]+$ ]]; then
        printf 'softnet cpu%d: processed=%u dropped=%u time_squeeze=%u\n' "$idx" "0x$c1" "0x$c2" "0x$c3"
      fi
      idx=$((idx + 1))
    done < /proc/net/softnet_stat
  fi

  return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
