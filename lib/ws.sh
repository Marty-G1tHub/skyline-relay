#!/usr/bin/env bash
# Independent WS state. No writes to the primary stack; never export a stale tunnel.
# shellcheck shell=bash disable=SC2034
WS_DIR="${WS_DIR:-/root/skyline-ws}"
ws_validate() {
  case "$WS_MODE" in quick|domain) ;; *) die "WS mode: quick|domain";; esac
  [[ "$WS_UUID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "invalid WS UUID"
  [[ "$WS_PATH" =~ ^/[a-zA-Z0-9_-]+$ ]] || die "invalid WS path"
  is_valid_port "$WS_PORT" || die "invalid loopback WS port"
  case "$WS_PORT" in 22|443|40000) die "reserved WS port";; esac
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
  systemctl is-active --quiet skyline-ws.service || return 1
  [ "$(systemctl show skyline-ws.service -p InvocationID --value)" = "$(jq -r .backend_invocation "$WS_DIR/state.json")" ] || return 1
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
# Reuse HY2's routing and outbounds verbatim; replace only inbound/listener and logs.
ws_server() {
  render_xray_config | jq --arg u "$WS_UUID" --arg p "$WS_PATH" --argjson port "$WS_PORT" '
    .log={loglevel:"warning",access:"none"}
    | .inbounds=[{tag:"ws-backup",listen:"127.0.0.1",port:$port,protocol:"vless",
        settings:{clients:[{id:$u}],decryption:"none"},
        streamSettings:{network:"ws",security:"none",wsSettings:{path:$p}},
        sniffing:{enabled:true,destOverride:["http","tls","quic"],routeOnly:true}}]
    | .routing.rules |= map(if has("inboundTag") then .inboundTag=["ws-backup"] else . end)'
}
