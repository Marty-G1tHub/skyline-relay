#!/usr/bin/env bash
# 轮换全部客户端凭据，让旧订阅/旧客户端配置立刻失效（端口、SNI/dest、证书、SSH、WARP 都不变）：
#   HY2 密码（sing-box）、REALITY UUID + x25519 密钥对 + shortId、Salamander 混淆密码（若已配置）、
#   WS UUID + path（若已启用 WS 及 /root/skyline-ws/state.json）、订阅 token（若启用了订阅）。
#   tools/rotate-secrets.sh                 备份 → 生成新凭据 → 幂等部署(含 verify、重新生成客户端文件) → 失败自动回滚
#   tools/rotate-secrets.sh --prune         同上，成功后删除其它旧备份（只留本次这一个回滚点；旧备份里也含旧凭据）
#   tools/rotate-secrets.sh --rollback DIR  把某次轮换前的备份（/root/skyline-backup-*）整体还原并重启服务
# 备份目录 /root/skyline-backup-<时间>（700）：secrets、state.env、sing-box 主配置、WS 状态/配置、clients。里面是“旧凭据”，确认新的没问题后可手动删除。
# 轮换后：客户端必须重新导入 /root/skyline/clients/ 里新生成的文件；旧凭据在服务端不再被接受。
set -euo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/common.sh"
[ "$(id -u)" -eq 0 ] || die "需要 root"
BACKUP_ROOT="${BACKUP_ROOT:-/root}"
WS_DIR="${WS_DIR:-/root/skyline-ws}"
WS_STATE="$WS_DIR/state.json"
WS_SIDECAR_CFG=/etc/skyline-ws/config.json
SB_CFG=/usr/local/etc/sing-box/config.json
LEGACY_XRAY_CFG=/usr/local/etc/xray/config.json
LEGACY_SB_CFG=/etc/sing-box-reality/config.json

restart_services() {
  if [ -f /etc/systemd/system/skyline-box.service ]; then systemctl restart skyline-box || true; fi
  if [ -f /etc/systemd/system/skyline-ws.service ] && { systemctl is-active --quiet skyline-ws 2>/dev/null || systemctl is-enabled --quiet skyline-ws 2>/dev/null; }; then systemctl restart skyline-ws || true; fi
  # 兼容未迁移的旧备份还原
  if [ -f "$LEGACY_XRAY_CFG" ] && [ ! -f /etc/systemd/system/skyline-box.service ]; then systemctl restart xray || true; fi
  if [ -f "$LEGACY_SB_CFG" ] && [ -f /etc/systemd/system/sb-reality.service ]; then systemctl restart sb-reality || true; fi
  sleep 2
}

restore_from() { # $1=备份目录
  local B="$1"
  grep -qx 'SKYLINE_SCHEMA=2' "$B/state.env" || die "拒绝还原未验收的旧版本状态"
  [ -s "$B/manifest" ] || die "不是有效的轮换备份: $B"
  install -m 600 "$B/secrets" "$SECRETS_FILE"
  install -m 600 "$B/state.env" "$STATE_FILE"
  if [ -f "$B/sub.env" ]; then install -m 600 "$B/sub.env" "$SKYLINE_DIR/sub.env"; fi
  if [ -f "$B/ws-state.json" ]; then install -d -m 700 "$WS_DIR"; install -m 600 "$B/ws-state.json" "$WS_STATE"; fi
  if [ -f "$B/skyline-ws-config.json" ]; then install -d -m 750 -o root -g xray /etc/skyline-ws; install -m 640 -o root -g xray "$B/skyline-ws-config.json" "$WS_SIDECAR_CFG"; fi
  if [ -f "$B/sing-box-config.json" ]; then install -m 640 -o root -g xray "$B/sing-box-config.json" "$SB_CFG"; fi
  if [ -f "$B/xray-config.json" ] && [ ! -f "$B/sing-box-config.json" ]; then install -m 640 -o root -g xray "$B/xray-config.json" "$LEGACY_XRAY_CFG"; fi
  if [ -f "$B/sb-config.json" ] && [ ! -f "$B/sing-box-config.json" ]; then install -D -m 600 "$B/sb-config.json" "$LEGACY_SB_CFG"; fi
  if [ -d "$B/clients" ]; then rm -rf "$SKYLINE_DIR/clients"; cp -a "$B/clients" "$SKYLINE_DIR/clients"; fi
  restart_services
}

PRUNE=0; ROLLBACK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --prune) PRUNE=1; shift;;
    --rollback) ROLLBACK="${2:-}"; [ -n "$ROLLBACK" ] || die "--rollback 需要备份目录"; shift 2;;
    -h|--help) sed -n '2,9p' "$0"; exit 0;;
    *) die "未知参数 $1";;
  esac
done

require_managed_install
if [ -n "$ROLLBACK" ]; then
  step "还原 $ROLLBACK"
  restore_from "$ROLLBACK"
  "$KIT_DIR/verify-skyline.sh" --local | tail -1
  log "已还原到该备份对应的凭据与配置"; exit 0
fi

[ -r "$STATE_FILE" ] && [ -r "$SECRETS_FILE" ] || die "没有 $STATE_FILE / $SECRETS_FILE：不是用本工具包部署的机器"
need_cmd openssl; need_cmd jq
load_state
require_managed_install
resolve_params

# ---- 1. 备份 ----
BK="$BACKUP_ROOT/skyline-backup-$(date +%Y%m%d-%H%M%S)"
step "1/4 备份当前凭据与配置 → $BK"
(umask 077; mkdir -p "$BK")
cp -p "$SECRETS_FILE" "$BK/secrets"; cp -p "$STATE_FILE" "$BK/state.env"
if [ -f "$SKYLINE_DIR/sub.env" ]; then cp -p "$SKYLINE_DIR/sub.env" "$BK/sub.env"; fi
if [ -f "$WS_STATE" ]; then cp -p "$WS_STATE" "$BK/ws-state.json"; fi
if [ -f "$WS_SIDECAR_CFG" ]; then cp -p "$WS_SIDECAR_CFG" "$BK/skyline-ws-config.json"; fi
if [ -f "$SB_CFG" ]; then cp -p "$SB_CFG" "$BK/sing-box-config.json"; fi
if [ -f "$LEGACY_XRAY_CFG" ]; then cp -p "$LEGACY_XRAY_CFG" "$BK/xray-config.json"; fi
if [ -f "$LEGACY_SB_CFG" ]; then cp -p "$LEGACY_SB_CFG" "$BK/sb-config.json"; fi
if [ -d "$SKYLINE_DIR/clients" ]; then cp -a "$SKYLINE_DIR/clients" "$BK/clients"; fi
echo "rotate-secrets $(date -u +%FT%TZ)" > "$BK/manifest"
chmod -R go-rwx "$BK"
ls -1 "$SKYLINE_DIR/backup" 2>/dev/null | sort > "$BK/.deploy-backups-before" || true

# ---- 2. 生成新凭据（旧值全部丢弃）----
step "2/4 生成新凭据"
old_hy2="$HY2_PASSWORD"; old_uuid="${REALITY_UUID:-}"; old_sal="${SALAMANDER_PASSWORD:-}"
HY2_PASSWORD=$(rand_hex 20)
if [ "${REALITY_ENABLE:-0}" = 1 ] || [ -n "$old_uuid" ]; then
  unset REALITY_UUID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID
  reality_keygen
  [ "$REALITY_UUID" != "$old_uuid" ] || die "REALITY UUID 没有变化"
fi
if [ -n "${SALAMANDER_PORT:-}" ] || [ -n "$old_sal" ]; then
  SALAMANDER_PASSWORD=$(rand_hex 20)
  [ "$SALAMANDER_PASSWORD" != "$old_sal" ] || die "SALAMANDER_PASSWORD 没有变化"
fi
WS_ROTATED=0
if [ "${WS_BACKUP_MODE:-off}" != off ] || [ -f "$WS_STATE" ]; then
  old_ws_uuid="${WS_UUID:-}"; old_ws_path="${WS_PATH:-}"
  WS_UUID=$(cat /proc/sys/kernel/random/uuid)
  WS_PATH="/$(rand_hex 12)"
  [ "$WS_UUID" != "$old_ws_uuid" ] && [ "$WS_PATH" != "$old_ws_path" ] || die "WS 凭据没有变化"
  WS_ROTATED=1
fi
if [ "${WITH_SUB:-0}" = 1 ]; then SUB_TOKEN=$(rand_token); fi
[ "$HY2_PASSWORD" != "$old_hy2" ] || die "HY2 密码没有变化"
resolve_params
save_state
if [ "$WS_ROTATED" = 1 ]; then
  if [ -f "$WS_STATE" ]; then
    WT=$(mktemp); jq --arg u "$WS_UUID" --arg p "$WS_PATH" '.uuid=$u | .path=$p | .ready=false' "$WS_STATE" > "$WT"
    install -m 600 "$WT" "$WS_STATE"; rm -f "$WT"
  fi
  if [ -f "$WS_SIDECAR_CFG" ]; then
    # shellcheck source=lib/ws.sh
    . "$KIT_DIR/lib/ws.sh"
    if [ -f "$WS_STATE" ]; then
      WS_PORT=$(jq -r '.port // 18080' "$WS_STATE")
      WS_MODE=$(jq -r '.mode // "quick"' "$WS_STATE")
    fi
    WT=$(mktemp)
    if ! ( WS_PORT="${WS_PORT:-18080}" WS_BACKUP_MODE="${WS_MODE:-quick}" ws_server > "$WT" && sing-box check -c "$WT" >"$WT.out" 2>&1 && ! grep -qi deprecated "$WT.out" ); then
      [ -s "$WT.out" ] && cat "$WT.out" >&2 || true
      rm -f "$WT" "$WT.out"
      warn "WS sidecar 配置生成/校验失败 → 自动回滚到 $BK"
      restore_from "$BK"
      die "轮换失败，已回滚（旧凭据继续有效）"
    fi
    rm -f "$WT.out"
    install -m 640 -o root -g xray "$WT" "$WS_SIDECAR_CFG"; rm -f "$WT"
    if systemctl is-active --quiet skyline-ws 2>/dev/null; then
      systemctl restart skyline-ws || { warn "skyline-ws 重启失败 → 自动回滚到 $BK"; restore_from "$BK"; die "轮换失败，已回滚"; }
    fi
  fi
fi
log "  HY2 密码 / REALITY UUID / x25519 密钥对 / shortId${SALAMANDER_PORT:+ / Salamander 密码}$([ "$WS_ROTATED" = 1 ] && echo " / WS 凭据")${SUB_TOKEN:+ / 订阅 token} 已重新生成（不显示）"

# ---- 3. 部署（幂等：只会改 sing-box 配置与客户端文件；内含 verify）----
step "3/4 部署并验证"
if ! "$KIT_DIR/deploy-skyline.sh"; then
  warn "部署/验证失败 → 自动回滚到 $BK"
  restore_from "$BK"
  "$KIT_DIR/verify-skyline.sh" --local | tail -1 || true
  die "轮换失败，已回滚（旧凭据继续有效）"
fi
if [ "$WS_ROTATED" = 1 ] && [ -f "$WS_STATE" ]; then
  if "$KIT_DIR/tools/ws-backup.sh" --verify; then
    "$KIT_DIR/gen-clients.sh" --out "$SKYLINE_DIR/clients" --quiet || true
    if [ "${WITH_SUB:-0}" = 1 ]; then
      if "$KIT_DIR/gen-clients.sh" --publish /var/lib/skyline-sub --quiet; then
        chown -R root:xray /var/lib/skyline-sub
        chmod 750 /var/lib/skyline-sub
        chmod 640 /var/lib/skyline-sub/* 2>/dev/null || true
      else
        warn "WS 轮换后的订阅目录刷新失败"
      fi
    fi
  else
    warn "WS 凭据已轮换，但自动核验未通过；请确认隧道就绪后运行 tools/ws-backup.sh --verify 并重新运行 gen-clients.sh"
  fi
fi

# ---- 4. 收尾：本次部署产生的回滚备份已被 $BK 覆盖，删掉（它们含旧凭据）----
step "4/4 清理"
while read -r d; do
  if [ -n "$d" ] && ! grep -qxF "$d" "$BK/.deploy-backups-before"; then rm -rf "${SKYLINE_DIR:?}/backup/$d"; fi
done < <(ls -1 "$SKYLINE_DIR/backup" 2>/dev/null || true)
rm -f "$BK/.deploy-backups-before"
if [ "$PRUNE" = 1 ]; then
  for d in "$BACKUP_ROOT"/skyline-backup-*; do
    if [ -d "$d" ] && [ "$d" != "$BK" ]; then rm -rf "$d"; log "  已删除旧备份 $d"; fi
  done
  rm -rf "${SKYLINE_DIR:?}/backup"/* 2>/dev/null || true
fi
log "完成。新客户端文件: $SKYLINE_DIR/clients/ ；回滚点: $BK （还原: tools/rotate-secrets.sh --rollback $BK）"
