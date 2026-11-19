#!/usr/bin/env bash
# 已部署机器上单独开关三个可选调优（默认全关，见 deploy-skyline.sh --help），不动 sshd / fail2ban / nftables / 证书 / WARP：
#   STREAM_TUNE  通用长连接保活（Xray connIdle 1800s + 两核 keepalive 30s/15s）        需重启 xray + sb-reality
#   TCP_TUNE     通用 TCP sysctl（/etc/sysctl.d/99-skyline-tcp.conf）                      只 sysctl，不重启
#   RITHMIC_PIN  Rithmic/ATAS 钉死 direct（config/direct-pin-*.txt，排在 WARP 前）     需重启 xray + sb-reality
# 用法：
#   tools/apply-stream-tune.sh [--check]            只渲染 + xray -test + sing-box check + 显示将变化的项（不改任何东西，默认）
#   tools/apply-stream-tune.sh --apply [选项...]    备份 → 安装 → 需要时重启 xray / sb-reality（各断开约 2-5 秒）→ 健康检查，失败自动回滚
#   tools/apply-stream-tune.sh --disable            一键全部关闭并恢复默认（= --apply --no-stream-tune --no-tcp-tune --no-rithmic-pin；--revert 同义）
#   选项（可与 --check / --apply 组合；不写的项保持 state.env 当前值）：
#     --stream-tune | --no-stream-tune   --tcp-tune | --no-tcp-tune   --rithmic-pin | --no-rithmic-pin   --all（三项全开）
#   兼容旧用法：不带任何选项的 --check / --apply 等同 --stream-tune。
# 在 VPS 上以 root 运行（工具包可放在任意目录；读 /root/skyline/state.env 与 secrets）。不打印任何秘密。
set -euo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
cd "$HERE"
# shellcheck source=lib/common.sh
. ./lib/common.sh
MODE=--check; W_ST=""; W_TT=""; W_RP=""
for a in "$@"; do
  case "$a" in
    --check|--apply) MODE="$a";;
    --disable|--revert) MODE=--apply; W_ST=0; W_TT=0; W_RP=0;;
    --stream-tune) W_ST=1;; --no-stream-tune) W_ST=0;;
    --tcp-tune) W_TT=1;; --no-tcp-tune) W_TT=0;;
    --rithmic-pin) W_RP=1;; --no-rithmic-pin) W_RP=0;;
    --all) W_ST=1; W_TT=1; W_RP=1;;
    -h|--help) sed -n '2,13p' "$0"; exit 0;;
    *) die "未知参数: $a（见 $0 --help）";;
  esac
done
[ -z "$W_ST$W_TT$W_RP" ] && W_ST=1   # 旧用法
[ "$(id -u)" -eq 0 ] || die "需要 root"
[ -r "$STATE_FILE" ] || die "没有 $STATE_FILE"
need_cmd jq; need_cmd xray; need_cmd sing-box
load_state
require_managed_install
[ -n "$W_ST" ] && STREAM_TUNE=$W_ST
[ -n "$W_TT" ] && TCP_TUNE=$W_TT
[ -n "$W_RP" ] && RITHMIC_PIN=$W_RP
resolve_params
XC=/usr/local/etc/xray/config.json; SC=/etc/sing-box-reality/config.json
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
render_xray_config > "$T/xray.json"
[ "$REALITY_ENABLE" = 1 ] && printf %s "$(render_reality_config)" > "$T/sb.json"   # 无结尾换行：与 render_all / verify-skyline 期望逐字节一致
xray run -test -config "$T/xray.json" >"$T/xt.out" 2>&1 || { tail -5 "$T/xt.out" >&2; die "xray -test 失败（未改动线上）"; }
chown -R xray:xray /var/log/xray 2>/dev/null || true
if [ -f "$T/sb.json" ]; then sing-box check -c "$T/sb.json" >"$T/sc.out" 2>&1 || { tail -5 "$T/sc.out" >&2; die "sing-box check 失败（未改动线上）"; }; fi
log "渲染 + xray -test + sing-box check 通过（STREAM_TUNE=$STREAM_TUNE TCP_TUNE=$TCP_TUNE RITHMIC_PIN=$RITHMIC_PIN）"
TT_CUR=0; [ -e /etc/sysctl.d/99-skyline-tcp.conf ] && TT_CUR=1
if [ "$TCP_TUNE" = 1 ]; then render_tpl "$TPL_DIR/sysctl-99-skyline-tcp.conf.tpl" > "$T/99-skyline-tcp.conf"; fi
TTCH=0
if [ "$TCP_TUNE" = 1 ] && ! cmp -s "$T/99-skyline-tcp.conf" /etc/sysctl.d/99-skyline-tcp.conf; then TTCH=1; echo "== 将安装/更新 /etc/sysctl.d/99-skyline-tcp.conf（TCP_TUNE=1，只 sysctl 不重启）"; fi
if [ "$TCP_TUNE" = 0 ] && { [ "$TT_CUR" = 1 ] || [ -e "$SKYLINE_DIR/tcp-tune.orig" ]; }; then TTCH=1; echo "== 将删除 /etc/sysctl.d/99-skyline-tcp.conf 并恢复启用前的 sysctl 值（TCP_TUNE=0）"; fi
if [ "$TCP_TUNE" = 0 ] && grep -qs '^net.ipv4.tcp_slow_start_after_idle=0' /etc/sysctl.d/99-skyline-net.conf; then
  warn "旧版 /etc/sysctl.d/99-skyline-net.conf 里仍含 TCP 调优行：重跑 deploy-skyline.sh 会换成新模板（不含这些行）；或现在一并替换（--apply 时自动处理）"; TTCH=1
fi
# 只比较“非秘密”的结构：去掉用户/密钥后做规范化 diff
strip_x() { jq -S 'del(.inbounds[].settings.users)' "$1"; }
strip_s() { jq -S 'del(.inbounds[].users, .inbounds[].tls.reality.private_key, .inbounds[].tls.reality.short_id)' "$1"; }
XCH=0; SCH=0
if ! cmp -s "$T/xray.json" "$XC"; then XCH=1; echo "== Xray 将变化（已去掉秘密字段）:"; diff <(strip_x "$XC") <(strip_x "$T/xray.json") | grep -E '^[<>]' | cut -c1-160 | head -60 || true; fi
if [ -f "$T/sb.json" ] && ! cmp -s "$T/sb.json" "$SC"; then SCH=1; echo "== sing-box 将变化（已去掉秘密字段）:"; diff <(strip_s "$SC") <(strip_s "$T/sb.json") | grep -E '^[<>]' | cut -c1-160 | head -60 || true; fi
# 秘密字段必须与线上一致（防止用错 secrets 渲染导致所有客户端失效）
[ "$(jq -c '.inbounds[].settings.users' "$XC")" = "$(jq -c '.inbounds[].settings.users' "$T/xray.json")" ] || die "Xray 用户/密码与线上不一致，拒绝继续"
if [ -f "$T/sb.json" ]; then [ "$(jq -c '[.inbounds[].users, .inbounds[].tls.reality.private_key, .inbounds[].tls.reality.short_id]' "$SC")" = "$(jq -c '[.inbounds[].users, .inbounds[].tls.reality.private_key, .inbounds[].tls.reality.short_id]' "$T/sb.json")" ] || die "REALITY 用户/密钥与线上不一致，拒绝继续"; fi
if [ "$MODE" = --check ]; then log "--check：未改动任何东西。应用：$0 --apply [选项]；全部关闭：$0 --disable"; exit 0; fi
if [ "$TTCH" = 1 ]; then
  BS="/root/skyline-backup-tcptune-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$BS"
  cp -a /etc/sysctl.d/99-skyline-net.conf "$BS/" 2>/dev/null || true; cp -a /etc/sysctl.d/99-skyline-tcp.conf "$BS/" 2>/dev/null || true
  log "sysctl 备份: $BS"
  if grep -qs '^net.ipv4.tcp_slow_start_after_idle=0' /etc/sysctl.d/99-skyline-net.conf; then
    render_tpl "$TPL_DIR/sysctl-99-skyline-net.conf.tpl" > "$T/99-skyline-net.conf"; install -m 644 "$T/99-skyline-net.conf" /etc/sysctl.d/99-skyline-net.conf
    log "  99-skyline-net.conf 换成新模板（TCP 调优行已移到可选 99-skyline-tcp.conf）"
  fi
  if [ "$TCP_TUNE" = 1 ]; then tcp_tune_install "$T/99-skyline-tcp.conf"; log "  TCP_TUNE=1: 99-skyline-tcp.conf 已应用"
  else tcp_tune_remove force; log "  TCP_TUNE=0: 99-skyline-tcp.conf 已删除，sysctl 已恢复"; fi
fi
if [ "$XCH" = 0 ] && [ "$SCH" = 0 ]; then
  log "Xray / sing-box 配置已是目标状态，无需重启"
else
  B="/root/skyline-backup-streamtune-$(date +%Y%m%d-%H%M%S)"; install -d -m 700 "$B"
  cp -a "$XC" "$B/xray-config.json"; [ -f "$SC" ] && cp -a "$SC" "$B/sb-reality-config.json"; cp -a "$STATE_FILE" "$B/state.env"
  log "备份: $B"
  if [ "$XCH" = 1 ]; then
    install -m 640 -o root -g xray "$T/xray.json" "$XC"; systemctl restart xray; sleep 2
    if ! systemctl is-active --quiet xray; then install -m 640 -o root -g xray "$B/xray-config.json" "$XC"; systemctl restart xray; die "xray 启动失败，已回滚"; fi
    log "xray 已重启并运行"
  fi
  if [ "$SCH" = 1 ]; then
    install -m 640 -o root -g xray "$T/sb.json" "$SC"; systemctl restart sb-reality; sleep 2
    if ! systemctl is-active --quiet sb-reality; then install -m 640 -o root -g xray "$B/sb-reality-config.json" "$SC"; systemctl restart sb-reality; die "sb-reality 启动失败，已回滚（HY2 不受影响）"; fi
    log "sb-reality 已重启并运行"
  fi
fi
save_state
log "STREAM_TUNE=$STREAM_TUNE TCP_TUNE=$TCP_TUNE RITHMIC_PIN=$RITHMIC_PIN 已写入 $STATE_FILE（以后 deploy-skyline.sh 重跑保持）"
ss -Hlnup "sport = :$HY2_PORT" | grep -q xray && log "  HY2 UDP $HY2_PORT 监听中" || warn "  HY2 UDP $HY2_PORT 未监听"
[ "$REALITY_ENABLE" = 1 ] && { ss -Hltnp "sport = :$REALITY_PORT" | grep -q sing-box && log "  REALITY TCP $REALITY_PORT 监听中" || warn "  REALITY TCP $REALITY_PORT 未监听"; }
log "建议随后在本地跑只读 scripts/test-live-diff.sh <host> 确认无漂移"
