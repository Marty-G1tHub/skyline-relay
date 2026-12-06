#!/usr/bin/env bash
# 回滚：把 deploy-skyline.sh 某次运行前备份的配置文件放回原位。
#   tools/rollback.sh --list          列出备份
#   tools/rollback.sh <备份目录名>     还原（例如 20261027-120000），并重载相关服务
# 只回滚“被覆盖过的配置文件”（sing-box 主配置、nftables、sshd drop-in、fail2ban 等），不卸载软件。旧备份里的 Xray 路径仅作兼容读取。
# 要完全撤销 SSH 端口变更：还原后确认 sshd 同时监听 22，再按需调整。
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/common.sh"
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 1; }
if [ "${1:-}" = "--list" ] || [ $# -eq 0 ]; then ls -1 "$SKYLINE_DIR/backup" 2>/dev/null || echo "（无备份）"; exit 0; fi
require_managed_install
[[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "备份名无效，拒绝跨目录恢复"
B="$SKYLINE_DIR/backup/$1/rootfs"
[ -d "$B" ] || [ -s "$SKYLINE_DIR/backup/$1/created.list" ] || { echo "备份不存在: $SKYLINE_DIR/backup/$1" >&2; exit 1; }
[ -d "$B" ] || B=/nonexistent
( [ -d "$B" ] && cd "$B" && find . -type f || true ) | while read -r f; do
  dst="/${f#./}"; echo "还原 $dst"; install -D -m "$(stat -c %a "$B/$f")" "$B/$f" "$dst"
done
# 先停掉可能被这次回滚删掉的单元，避免 unit 文件先消失后无法 disable。
if grep -qsE 'sing-box-reality/config.json|sb-reality.service' "$SKYLINE_DIR/backup/$1/created.list" 2>/dev/null; then systemctl disable --now sb-reality >/dev/null 2>&1 || systemctl stop sb-reality >/dev/null 2>&1 || true; fi
if grep -qsE 'skyline-box.service|/usr/local/etc/sing-box/config.json' "$SKYLINE_DIR/backup/$1/created.list" 2>/dev/null; then systemctl stop skyline-box >/dev/null 2>&1 || true; fi
# 新建的可选单元先停用再删文件，避免 unit 已删后无法 disable。
if [ -s "$SKYLINE_DIR/backup/$1/created.list" ]; then
  while read -r nf; do
    case "$(basename "$nf")" in
      skyline-fq-tune.service|skyline-rps.service|skyline-route-monitor.timer|skyline-route-monitor.service|skyline-sub.service|skyline-cert-check.timer|skyline-cert-check.service|warp-watchdog.timer|warp-watchdog.service|skyline-ws.service|skyline-quick.service)
        systemctl disable --now "$(basename "$nf")" >/dev/null 2>&1 || true
        ;;
    esac
  done < "$SKYLINE_DIR/backup/$1/created.list"
fi
# 这次部署“新建”的文件（备份里没有旧版本）：删除，回到部署前的状态
if [ -s "$SKYLINE_DIR/backup/$1/created.list" ]; then
  while read -r nf; do case "$nf" in /usr/local/etc/xray/config.json|/usr/local/etc/sing-box/config.json) continue;; esac; [ -f "$nf" ] && { echo "删除新建文件 $nf"; rm -f "$nf"; }; done < "$SKYLINE_DIR/backup/$1/created.list"
fi
chown root:xray /usr/local/etc/sing-box/config.json 2>/dev/null || true
chown root:xray /usr/local/etc/xray/config.json 2>/dev/null || true
if [ -f /usr/local/etc/sing-box/config.json ] && command -v sing-box >/dev/null; then
  sing-box check -c /usr/local/etc/sing-box/config.json >/dev/null 2>&1 || echo "警告: sing-box 配置校验未通过" >&2
elif [ -f /usr/local/etc/xray/config.json ] && command -v xray >/dev/null; then
  xray run -test -config /usr/local/etc/xray/config.json >/dev/null 2>&1 || echo "警告: 旧版 xray 配置校验未通过" >&2
fi
systemctl daemon-reload
nft -c -f /etc/nftables.conf && nft -f /etc/nftables.conf || echo "警告: nftables 未重载" >&2
sshd -t && systemctl reload-or-restart ssh 2>/dev/null || systemctl reload-or-restart sshd 2>/dev/null || true
systemctl restart fail2ban || true
if [ -f /usr/local/etc/sing-box/config.json ] && [ -f /etc/systemd/system/skyline-box.service ]; then
  systemctl restart skyline-box 2>/dev/null || true
elif [ -f /usr/local/etc/xray/config.json ]; then
  systemctl restart xray 2>/dev/null || true
fi
if [ -f /etc/sing-box-reality/config.json ] && [ -f /etc/systemd/system/sb-reality.service ]; then systemctl restart sb-reality 2>/dev/null || true
else systemctl disable --now sb-reality >/dev/null 2>&1 || true; fi
# 端口跳跃表：还原后的 nftables.conf 若不含 skyline_nat（旧版没有 delete table 语句），显式移除
grep -q 'skyline_nat' /etc/nftables.conf || nft delete table inet skyline_nat 2>/dev/null || true
echo "完成。请用 verify-skyline.sh --local --infer 检查状态。"
