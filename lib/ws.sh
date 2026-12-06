#!/usr/bin/env bash
# 独立WS状态，不写主栈，也不输出过期的隧道地址。
# shellcheck shell=bash disable=SC2034
WS_DIR="${WS_DIR:-/root/skyline-ws}"
ws_validate() {
  case "$WS_MODE" in quick|domain) ;; *) die "WS模式必须是quick或domain";; esac
  [[ "$WS_UUID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "WS UUID格式无效"
  [[ "$WS_PATH" =~ ^/[a-zA-Z0-9_-]+$ ]] || die "WS路径无效"
  is_valid_port "$WS_PORT" || die "WS回环端口无效"
  case "$WS_PORT" in 22|443|40000) die "WS端口与保留端口冲突";; esac
}
ws_ready() {
  [ -r "$WS_DIR/state.json" ] || return 1
  jq -e '.ready==true' "$WS_DIR/state.json" >/dev/null || return 1
  WS_MODE=$(jq -r .mode "$WS_DIR/state.json")
  WS_HOST=$(jq -r .hostname "$WS_DIR/state.json")
  WS_UUID=$(jq -r .uuid "$WS_DIR/state.json")
  WS_PATH=$(jq -r .path "$WS_DIR/state.json")
  WS_PORT=$(jq -r .port "$WS_DIR/state.json")
  ws_validate
  [[ "$WS_HOST" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "$WS_HOST" == *.* ]] || return 1
  WS_BACKEND_UNIT=$(jq -r '.backend_unit // "skyline-ws.service"' "$WS_DIR/state.json")
  systemctl is-active --quiet "$WS_BACKEND_UNIT" || return 1
  if [ "$WS_BACKEND_UNIT" = "skyline-box.service" ]; then
    local sb_cfg="${WS_MAIN_CONFIG:-/usr/local/etc/sing-box/config.json}"
    [ -r "$sb_cfg" ] || return 1
    jq -e --arg u "$WS_UUID" --arg p "$WS_PATH" --argjson port "$WS_PORT" \
      '[.inbounds[] | select(.tag=="ws-backup" and .type=="vless" and .listen_port==$port and ((.users[0].uuid // "")==$u) and ((.transport.path // "")==$p))] | length==1' \
      "$sb_cfg" >/dev/null || return 1
    if [ -z "${WS_MAIN_CONFIG:-}" ] && command -v ss >/dev/null 2>&1; then
      ss -Hltn "sport = :$WS_PORT" | grep -q . || return 1
    fi
  else
    [ "$(systemctl show "$WS_BACKEND_UNIT" -p InvocationID --value)" = "$(jq -r .backend_invocation "$WS_DIR/state.json")" ] || return 1
  fi
  if [ "$WS_MODE" = quick ]; then
    [[ "$WS_HOST" =~ ^[a-z0-9-]+\.trycloudflare\.com$ ]] || return 1
    systemctl is-active --quiet skyline-quick.service || return 1
    [ "$(systemctl show skyline-quick.service -p InvocationID --value)" = "$(jq -r .tunnel_invocation "$WS_DIR/state.json")" ] || return 1
  fi
}
ws_outbound() {
  jq -n --arg h "$WS_HOST" --arg u "$WS_UUID" --arg p "$WS_PATH" --arg n "$WS_NAME" \
    '{type:"vless",tag:$n,server:$h,server_port:443,uuid:$u,tls:{enabled:true,server_name:$h},transport:{type:"ws",path:$p,headers:{Host:$h}}}'
}
ws_mihomo() {
  jq -cn --arg h "$WS_HOST" --arg u "$WS_UUID" --arg p "$WS_PATH" --arg n "$WS_NAME" \
    '{name:$n,type:"vless",server:$h,port:443,uuid:$u,network:"ws",tls:true,udp:true,servername:$h,"skip-cert-verify":false,"ws-opts":{path:$p,headers:{Host:$h}}}'
}
# 完整复用主进程的路由及出站，仅渲染回环 VLESS+WS 入站（独立 sidecar 用）。
ws_server() {
  SINGBOX_INBOUNDS=ws WS_BACKUP_MODE="${WS_BACKUP_MODE:-quick}" render_singbox_config
}
