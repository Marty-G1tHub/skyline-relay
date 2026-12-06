#!/usr/bin/env bash
# 找出/销毁 /root、sing-box 与 xray 配置目录里含凭据的陈旧备份副本（*.bak *.bak.* *.old *.orig *.debug 等）。
#   tools/cleanup-stale.sh           只列出（含是否含疑似凭据）
#   tools/cleanup-stale.sh --apply   shred 覆写后删除这些陈旧副本（含凭据的，以及空/极小的占位文件；其余不含凭据的只提示）
# 不碰：/root/skyline/backup/*（deploy-skyline.sh 的回滚备份，700 权限，有意保留）、/root/.acme.sh。
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 1; }
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/common.sh"
APPLY=0; [ "${1:-}" = "--apply" ] && APPLY=1
[ "$APPLY" != 1 ] || require_managed_install
n=0
while IFS= read -r f; do
  [ -f "$f" ] || continue
  cred=no; grep -qiE 'password|"auth"|"id" *:|private_key|privateKey|BEGIN [A-Z ]*PRIVATE|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{32,}' "$f" && cred=yes
  printf '%s  %s bytes  mtime=%s  含凭据=%s\n' "$f" "$(stat -c %s "$f")" "$(stat -c %y "$f" | cut -d. -f1)" "$cred"
  if [ "$APPLY" = 1 ] && { [ "$cred" = yes ] || [ "$(stat -c %s "$f")" -lt 16 ]; }; then shred -u "$f" && echo "  -> 已销毁"; n=$((n+1)); fi
done < <(find /root /usr/local/etc/sing-box /usr/local/etc/xray -maxdepth 1 -type f \( -name '*.bak' -o -name '*.bak.*' -o -name '*.old' -o -name '*.orig' -o -name '*.debug' -o -name '*.pre*' -o -name '*~' \) 2>/dev/null | sort)
[ "$APPLY" = 1 ] && echo "共销毁 $n 个" || echo "（仅列出；--apply 才会销毁含凭据/空占位的文件）"
