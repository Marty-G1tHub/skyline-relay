#!/usr/bin/env bash
# 回滚：把 deploy-edge.sh 某次运行前备份的配置文件放回原位。
#   tools/rollback.sh --list          列出备份
#   tools/rollback.sh <备份目录名>     还原（例如 20261027-120000），并重载相关服务
# 只回滚“被覆盖过的配置文件”（xray 配置、nftables、sshd drop-in、fail2ban 等），不卸载软件。
# 要完全撤销 SSH 端口变更：还原后确认 sshd 同时监听 22，再按需调整。
set -euo pipefail
EDGE_DIR="${EDGE_DIR:-/root/edge}"
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 1; }
if [ "${1:-}" = "--list" ] || [ $# -eq 0 ]; then ls -1 "$EDGE_DIR/backup" 2>/dev/null || echo "（无备份）"; exit 0; fi
B="$EDGE_DIR/backup/$1/rootfs"
[ -d "$B" ] || [ -s "$EDGE_DIR/backup/$1/created.list" ] || { echo "备份不存在: $EDGE_DIR/backup/$1" >&2; exit 1; }
[ -d "$B" ] || B=/nonexistent
( [ -d "$B" ] && cd "$B" && find . -type f || true ) | while read -r f; do
  dst="/${f#./}"; echo "还原 $dst"; install -D -m "$(stat -c %a "$B/$f")" "$B/$f" "$dst"
done
# 先停掉 REALITY 实例（sb-reality = sing-box；它的 unit 文件可能马上被删，之后就没法 disable --now 了）
if grep -qs 'sing-box-reality/config.json\|sb-reality.service' "$EDGE_DIR/backup/$1/created.list" 2>/dev/null; then systemctl disable --now sb-reality >/dev/null 2>&1 || systemctl stop sb-reality >/dev/null 2>&1 || true; fi
# 这次部署“新建”的文件（备份里没有旧版本）：删除，回到部署前的状态
if [ -s "$EDGE_DIR/backup/$1/created.list" ]; then
  while read -r nf; do case "$nf" in /usr/local/etc/xray/config.json) continue;; esac; [ -f "$nf" ] && { echo "删除新建文件 $nf"; rm -f "$nf"; }; done < "$EDGE_DIR/backup/$1/created.list"
fi
chown root:xray /usr/local/etc/xray/config.json 2>/dev/null || true
command -v xray >/dev/null && xray run -test -config /usr/local/etc/xray/config.json >/dev/null 2>&1 || echo "警告: xray 配置校验未通过" >&2
systemctl daemon-reload
nft -c -f /etc/nftables.conf && nft -f /etc/nftables.conf || echo "警告: nftables 未重载" >&2
sshd -t && systemctl reload-or-restart ssh 2>/dev/null || systemctl reload-or-restart sshd 2>/dev/null || true
systemctl restart fail2ban xray || true
# REALITY 只由 sb-reality(sing-box) 提供；xray@reality 保持 masked，回滚不会取消 mask（Xray REALITY 服务端会拒绝 sing-box 客户端）
if [ -f /etc/sing-box-reality/config.json ] && [ -f /etc/systemd/system/sb-reality.service ]; then systemctl restart sb-reality 2>/dev/null || true
else systemctl disable --now sb-reality >/dev/null 2>&1 || true; fi
# 端口跳跃表：还原后的 nftables.conf 若不含 edge_nat（旧版没有 delete table 语句），显式移除
grep -q 'edge_nat' /etc/nftables.conf || nft delete table inet edge_nat 2>/dev/null || true
echo "完成。请用 verify-edge.sh --local --infer 检查状态。"
