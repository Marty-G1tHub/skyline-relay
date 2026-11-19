#!/usr/bin/env bash
# 立即做一次完整系统更新（含内核/openssh 等），不动 cloudflare-warp（钉死版本，apt hold），保留已改过的配置文件。
#   tools/patch-now.sh              更新并报告是否需要重启
#   tools/patch-now.sh --reboot     更新后重启（重启后请跑 verify-skyline.sh --local）
# 安全：sshd 升级由 dpkg 触发 ssh 重启不会断开已有会话；仍建议先另开一个 ssh 会话保活。
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 1; }
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/common.sh"
require_managed_install
REBOOT=0; [ "${1:-}" = "--reboot" ] && REBOOT=1
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
dpkg -s cloudflare-warp >/dev/null 2>&1 && apt-mark hold cloudflare-warp >/dev/null
mkdir -p /var/lib/skyline; dpkg-query -W -f='${Package} ${Version}\n' > "/var/lib/skyline/pkgs-before-$(date +%Y%m%d-%H%M%S).txt"
apt-get update -qq
echo "== 可升级（hold 的不会动）"; apt list --upgradable 2>/dev/null | tail -n +2
apt-get -y -qq -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef full-upgrade
apt-get -y -qq autoremove --purge
sshd -t && echo "sshd -t OK"
echo "== cloudflare-warp: $(dpkg-query -W -f='${Version}' cloudflare-warp 2>/dev/null || echo 未安装)（应保持钉死版本）"
if [ -f /var/run/reboot-required ]; then echo "== 需要重启：$(cat /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ')"; else echo "== 无需重启"; fi
if [ "$REBOOT" = 1 ]; then echo "== 3 秒后重启"; sleep 3; systemctl reboot; fi
