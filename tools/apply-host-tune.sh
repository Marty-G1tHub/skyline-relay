#!/usr/bin/env bash
# 已部署机器上单独套用「主机稳定性 / 精简」项（默认全关，见 deploy-skyline.sh --help），不动 sshd / nftables / fail2ban / 证书 / WARP / 代理配置，
# 也不重启 xray / sb-reality：
#   OOMScoreAdjust  xray / sb-reality / xray-salamander 的 unit 加 OOMScoreAdjust=-500（工具包模板自带）；只 daemon-reload，
#                   并把已在运行的进程的 oom_score_adj 直接改成 -500（不重启）
#   CERT_RENEW_AT   证书续期 cron 改为每天一次、北京时间 HH:MM（默认 04:07）
#   SWAP_MB         >0 建 /swapfile-skyline + vm.swappiness=10；0 = 删除本工具建的 swap
#   JOURNAL_MAX     journald 上限（如 50M；会重启 systemd-journald 并清理到上限）；空 = 删除 drop-in
#   LEAN_SERVICES   1 = 停用 multipathd / apport（有多路径设备时保留 multipathd）；0 = 恢复本工具停用过的
# 用法：
#   tools/apply-host-tune.sh [--check]           只显示将变化的项（默认，不改任何东西）
#   tools/apply-host-tune.sh --apply [选项...]   备份 → 套用 → 校验，失败自动回滚
#   选项（不写的项保持 state.env 当前值）：--swap-mb N  --journal-max SIZE|none  --lean | --no-lean  --cert-renew-at HH:MM
# 在 VPS 上以 root 运行。不打印任何秘密。
set -Eeuo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--check; W_SW=""; W_JM=""; W_LN=""; W_CR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check|--apply) MODE="$1"; shift;;
    --swap-mb) W_SW="$2"; shift 2;;
    --journal-max) W_JM="$2"; shift 2;;
    --lean) W_LN=1; shift;; --no-lean) W_LN=0; shift;;
    --cert-renew-at) W_CR="$2"; shift 2;;
    -h|--help) sed -n '2,16p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[ "$(id -u)" -eq 0 ] || die "需要 root"
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
load_state
require_managed_install
[ -n "$W_SW" ] && SWAP_MB="$W_SW"
[ -n "$W_JM" ] && { [ "$W_JM" = none ] && JOURNAL_MAX="" || JOURNAL_MAX="$W_JM"; }
[ -n "$W_LN" ] && LEAN_SERVICES="$W_LN"
[ -n "$W_CR" ] && CERT_RENEW_AT="$W_CR"
resolve_params
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
render_all "$T/r" >/dev/null
UNITS=""; for u in xray.service sb-reality.service xray-salamander.service; do
  [ -e "$T/r/etc/systemd/system/$u" ] && [ -e "/etc/systemd/system/$u" ] && ! cmp -s "$T/r/etc/systemd/system/$u" "/etc/systemd/system/$u" && UNITS+="$u "
done
CRON_WANT="$(cert_renew_cron_line "$SKYLINE_DIR")"
CRON_CUR="$(crontab -l 2>/dev/null | grep -F renew-cert.sh || true)"
echo "== 计划（SWAP_MB=$SWAP_MB JOURNAL_MAX=${JOURNAL_MAX:-不动} LEAN_SERVICES=$LEAN_SERVICES CERT_RENEW_AT=$CERT_RENEW_AT 北京时间）"
[ -n "$UNITS" ] && echo "  unit 更新（只 daemon-reload + 运行中进程 oom_score_adj，不重启）: $UNITS" || echo "  unit: 已是最新"
[ "$CRON_CUR" = "$CRON_WANT" ] && echo "  续期 cron: 已是目标" || echo "  续期 cron: '$CRON_CUR' → '$CRON_WANT'"
echo "  swap: 当前 $(swapon --show=NAME,SIZE --noheadings 2>/dev/null | tr '\n' ' ' || true)→ 目标 $([ "$SWAP_MB" = 0 ] && echo 不由本工具管理 || echo "$SKYLINE_SWAPFILE ${SWAP_MB}MB")"
echo "  journald: 当前 $(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMG]' | head -1) → 上限 ${JOURNAL_MAX:-不动}"
echo "  lean: $([ "$LEAN_SERVICES" = 1 ] && echo "停用 $LEAN_UNITS（若存在）" || echo 不动)"
[ "$MODE" = --apply ] || { echo "（--check：未改动任何东西）"; exit 0; }

B="/root/skyline-backup-hosttune-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
cp -a "$STATE_FILE" "$B/state.env"; crontab -l > "$B/crontab" 2>/dev/null || true; cp -a /etc/fstab "$B/fstab"
for f in /etc/systemd/system/xray.service /etc/systemd/system/sb-reality.service /etc/systemd/system/xray-salamander.service \
         /etc/sysctl.d/99-skyline-swap.conf /etc/systemd/journald.conf.d/50-skyline.conf; do [ -e "$f" ] && cp -a "$f" "$B/"; done
log "备份: $B"
rollback() {
  warn "失败，回滚 unit / cron / state（swap/journald/lean 状态见上方输出）"
  for u in xray.service sb-reality.service xray-salamander.service; do [ -e "$B/$u" ] && install -m 644 "$B/$u" /etc/systemd/system/; done
  systemctl daemon-reload; [ -s "$B/crontab" ] && crontab "$B/crontab"; install -m 600 "$B/state.env" "$STATE_FILE"
}
trap 'rollback; rm -rf "$T"' ERR
for u in $UNITS; do install -m 644 "$T/r/etc/systemd/system/$u" /etc/systemd/system/; done
[ -n "$UNITS" ] && systemctl daemon-reload
oom_live_apply
if [ "$CRON_CUR" != "$CRON_WANT" ]; then ( crontab -l 2>/dev/null | grep -vF "renew-cert.sh" || true; echo "$CRON_WANT" ) | crontab -; fi
swap_apply "$T/r"; journald_apply "$T/r"; lean_apply
save_state
trap 'rm -rf "$T"' ERR
# 校验
for s in xray sb-reality; do
  systemctl cat "$s" >/dev/null 2>&1 || continue
  pid=$(systemctl show "$s" -p MainPID --value); [ "$pid" != 0 ] && log "  $s oom_score_adj=$(cat "/proc/$pid/oom_score_adj")（unit: $(systemctl show "$s" -p OOMScoreAdjust --value)）"
done
log "  续期 cron: $(crontab -l | grep -F renew-cert.sh | awk '{print $1, $2, $3, $4, $5}')（服务器时区 $(date +%Z)）"
log "  swap: $(swapon --show=NAME,SIZE --noheadings | tr '\n' ' ') swappiness=$(sysctl -n vm.swappiness)"
log "  journald: $(journalctl --disk-usage 2>/dev/null)"
for u in $LEAN_UNITS; do systemctl cat "$u" >/dev/null 2>&1 && log "  $u: $(systemctl is-active "$u" 2>/dev/null || true)/$(systemctl is-enabled "$u" 2>/dev/null || true)"; done
log "完成（xray / sb-reality 未重启）。回滚: 恢复 $B 里的文件，或 --apply --swap-mb 0 --journal-max none --no-lean"
