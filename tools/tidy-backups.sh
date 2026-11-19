#!/usr/bin/env bash
# 备份整理：各类备份每类只留最新 N 份（默认 3），剩下的（连同 clients.log、/root/skyline/backup）全部收紧为仅 root 可读。
# 备份里有密码/密钥/UUID，越少越好、权限越紧越好。名字含 -audit- 的备份永远保留。
# 类别：/root/skyline-backup-<类>-<时间戳>（按 <类> 分组）、/root/skyline 下 clients.bak-*、kit-prev-*、kit-backup-clients-*、state.env.bak-*、secrets.bak-*
# 用法（VPS 上 root）：
#   tools/tidy-backups.sh [--check] [--keep N]   只列出将删除 / 将收紧权限的项（默认，不改任何东西）
#   tools/tidy-backups.sh --apply [--keep N]     执行（删除不可恢复；先确认 --check 的清单）
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--check; KEEP=3; ROOT_DIR="${TIDY_ROOT:-/root}"; ED="${TIDY_SKYLINE_DIR:-$SKYLINE_DIR}"
while [ $# -gt 0 ]; do
  case "$1" in
    --check|--apply) MODE="$1"; shift;;
    --keep) KEEP="$2"; shift 2;;
    -h|--help) sed -n '2,7p' "$0"; exit 0;;
    *) die "未知参数: $1（见 $0 --help）";;
  esac
done
[[ "$KEEP" =~ ^[0-9]+$ ]] && [ "$KEEP" -ge 1 ] || die "--keep 至少 1"
[ -n "${TIDY_ROOT:-}" ] || [ "$(id -u)" -eq 0 ] || die "需要 root"
[ "$MODE" != --apply ] || require_managed_install
cat_of() { # 路径 → 类别名
  local b; b=$(basename "$1")
  case "$b" in
    skyline-backup-*) b=${b%.tgz}; echo "${b%-[0-9]*-[0-9]*}" | sed -E 's/-[0-9]{8,10}$//';;
    clients.bak-*) echo clients.bak;; kit-prev-*) echo kit-prev;; kit-backup-clients-*) echo kit-backup-clients;;
    state.env.bak-*) echo state.env.bak;; secrets.bak-*) echo secrets.bak;; *) echo other;;
  esac
}
mapfile -t ALL < <( { find "$ROOT_DIR" -maxdepth 1 -name 'skyline-backup-*'; find "$ED" -maxdepth 1 \( -name 'clients.bak-*' -o -name 'kit-prev-*' -o -name 'kit-backup-clients-*' -o -name 'state.env.bak-*' -o -name 'secrets.bak-*' \); } 2>/dev/null | sort)
declare -A seen=()
DEL=(); KEEPS=()
# 每类按 mtime 新→旧
while IFS=$'\t' read -r _ c p; do
  if [[ "$(basename "$p")" == *-audit-* ]]; then KEEPS+=("$p"); continue; fi
  seen[$c]=$(( ${seen[$c]:-0} + 1 ))
  if [ "${seen[$c]}" -le "$KEEP" ]; then KEEPS+=("$p"); else DEL+=("$p"); fi
done < <(for p in "${ALL[@]}"; do printf '%s\t%s\t%s\n' "$(stat -c %Y "$p")" "$(cat_of "$p")" "$p"; done | sort -t$'\t' -k2,2 -k1,1nr)
echo "== 保留（每类最新 $KEEP 份 + 所有 *-audit-*）: ${#KEEPS[@]} 项"; printf '   %s\n' "${KEEPS[@]}"
echo "== 将删除: ${#DEL[@]} 项"; [ ${#DEL[@]} -gt 0 ] && printf '   %s\n' "${DEL[@]}"
LOOSE=(); for p in "${KEEPS[@]}" "$ED/clients.log" "$ED/backup"; do [ -e "$p" ] || continue; [ -n "$(find "$p" -perm /077 ! -type l 2>/dev/null | head -1)" ] && LOOSE+=("$p"); done
echo "== 将收紧权限（go-rwx）: ${#LOOSE[@]} 项"; [ ${#LOOSE[@]} -gt 0 ] && printf '   %s\n' "${LOOSE[@]}"
[ "$MODE" = --apply ] || { echo "（--check：未改动任何东西）"; exit 0; }
for p in "${DEL[@]}"; do rm -rf -- "$p"; done
for p in "${LOOSE[@]}"; do chmod -R go-rwx -- "$p"; done
log "完成：删除 ${#DEL[@]} 项，收紧 ${#LOOSE[@]} 项"
