#!/usr/bin/env bash
# Add an independent loopback VLESS/WS backend. Never restart HY2, REALITY, SSH or nft.
# --mode quick|domain [--hostname proxy.example.com] [--port 18080]
# --render-dir DIR renders only, without downloads or services. --verify refreshes readiness.
# Domain mode requires an ALREADY configured authorized HTTPS/CDN ingress to the loopback backend.
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
# shellcheck source=lib/common.sh
. lib/common.sh
# shellcheck source=lib/ws.sh
. lib/ws.sh
WS_MODE=quick; WS_HOST=""; WS_PORT=18080; RENDER=""; VERIFY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) WS_MODE="$2"; shift 2;;
    --hostname) WS_HOST="$2"; shift 2;;
    --port) WS_PORT="$2"; shift 2;;
    --render-dir) RENDER="$2"; shift 2;;
    --verify) VERIFY=1; shift;;
    -h|--help) printf '%s\n' 'tools/ws-backup.sh --mode quick|domain [--hostname HOST] [--port N] [--render-dir DIR] [--verify]'; exit 0;;
    *) die "unknown argument: $1";;
  esac
done
umask 077
load_state
[ -n "$RENDER" ] && { SERVER_IP="${SERVER_IP:-203.0.113.10}"; HY2_PASSWORD="${HY2_PASSWORD:-TESTPASSWORD}"; }
resolve_params
WS_UUID=$(cat /proc/sys/kernel/random/uuid); WS_PATH="/$(rand_hex 12)"
if [ -r "$WS_DIR/state.json" ]; then
  WS_MODE=$(jq -r .mode "$WS_DIR/state.json"); WS_HOST=$(jq -r .hostname "$WS_DIR/state.json")
  WS_UUID=$(jq -r .uuid "$WS_DIR/state.json"); WS_PATH=$(jq -r .path "$WS_DIR/state.json"); WS_PORT=$(jq -r .port "$WS_DIR/state.json")
  [ "$VERIFY" = 1 ] || die "WS state exists; use --verify. No service was changed"
fi
ws_validate
if [ "$WS_MODE" = domain ]; then
  [[ "$WS_HOST" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "$WS_HOST" == *.* ]] || die "domain requires --hostname"
fi
T=$(mktemp -d); CPID=""; NEW_STARTED=0; SUCCESS=0
cleanup() { if [ "$NEW_STARTED" = 1 ] && [ "$SUCCESS" = 0 ]; then systemctl stop skyline-quick.service skyline-ws.service >/dev/null 2>&1 || true; fi; [ -z "$CPID" ] || { kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true; }; rm -rf "$T"; }
trap cleanup EXIT
ws_server > "$T/config.json"
xray run -test -config "$T/config.json" >"$T/check.log" 2>&1 || die "WS xray config validation failed"
render_tpl templates/skyline-ws.service.tpl > "$T/skyline-ws.service"
render_tpl templates/skyline-quick.service.tpl > "$T/skyline-quick.service"
if [ -n "$RENDER" ]; then
  mkdir -p "$RENDER"; chmod 700 "$RENDER"
  cp "$T/config.json" "$T/skyline-ws.service" "$RENDER/"
  [ "$WS_MODE" != quick ] || cp "$T/skyline-quick.service" "$RENDER/"
  exit 0
fi
need_cmd sing-box; need_cmd python3
[ "$(id -u)" = 0 ] || die "root required"
[ -d /run/systemd/system ] || die "systemd required"
case "$(uname -m)" in x86_64|amd64) ;; *) die "only pinned amd64 binaries supported";; esac
getent passwd xray >/dev/null || die "existing primary-stack xray user required"
mkdir -p "$WS_DIR"; chmod 700 "$WS_DIR"
# Invalidate old readiness BEFORE any network checks. --verify never changes units or starts services.
if [ "$VERIFY" = 1 ]; then
  jq '.ready=false' "$WS_DIR/state.json" > "$T/state.json"; install -m 600 "$T/state.json" "$WS_DIR/state.json"
else
  for unit in skyline-ws.service skyline-quick.service; do
    [ ! -e "/etc/systemd/system/$unit" ] || die "existing unit; refusing takeover: $unit"
  done
  [ ! -e /etc/skyline-ws ] || die "existing backend config; refusing takeover"
  ss -Hltn "sport = :$WS_PORT" | grep -q . && die "loopback port occupied"
  if [ "$WS_MODE" = quick ]; then
    curl -fsSL --retry 2 -o "$T/cloudflared" "$CLOUDFLARED_URL_AMD64"
    [ "$(sha256sum "$T/cloudflared" | cut -d' ' -f1)" = "$CLOUDFLARED_BIN_SHA256_AMD64" ] || die "cloudflared checksum mismatch"
    install -d -m 755 /usr/local/lib/skyline-relay
    install -m 755 "$T/cloudflared" /usr/local/lib/skyline-relay/cloudflared
  fi
  install -d -m 750 -o root -g xray /etc/skyline-ws
  install -m 640 -o root -g xray "$T/config.json" /etc/skyline-ws/config.json
  install -m 644 "$T/skyline-ws.service" /etc/systemd/system/skyline-ws.service
  [ "$WS_MODE" != quick ] || install -m 644 "$T/skyline-quick.service" /etc/systemd/system/skyline-quick.service
  # Save recovery credentials before starting; never claim a usable node until authentication succeeds.
  jq -n --arg m "$WS_MODE" --arg h "$WS_HOST" --arg u "$WS_UUID" --arg p "$WS_PATH" --argjson port "$WS_PORT" \
    '{mode:$m,hostname:$h,uuid:$u,path:$p,port:$port,ready:false}' > "$WS_DIR/state.json"
  systemctl daemon-reload
  NEW_STARTED=1
  systemctl start skyline-ws.service
  [ "$WS_MODE" != quick ] || systemctl start skyline-quick.service
fi
systemctl is-active --quiet skyline-ws.service || die "WS backend not active"
BI=$(systemctl show skyline-ws.service -p InvocationID --value); TI=""
if [ "$WS_MODE" = quick ]; then
  systemctl is-active --quiet skyline-quick.service || die "temporary tunnel is stopped; no old hostname exported"
  TI=$(systemctl show skyline-quick.service -p InvocationID --value)
  for _ in $(seq 1 30); do
    WS_HOST=$(journalctl --no-pager -o cat "_SYSTEMD_INVOCATION_ID=$TI" | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | cut -d/ -f3 | sort -u)
    [ -n "$WS_HOST" ] && break
    sleep 2
  done
  [[ "$WS_HOST" =~ ^[a-z0-9-]+\.trycloudflare\.com$ ]] || die "no unique current temporary hostname"
fi
# Actual public TLS + WS + authenticated VLESS + HTTPS data-plane check; never skip TLS validation.
ws_test() {
  local uuid="$1" port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  WS_NAME=verify ws_outbound | jq --arg u "$uuid" --argjson p "$port" \
    '{log:{level:"error"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$p}],outbounds:[. + {uuid:$u}]}' > "$T/client.json"
  sing-box run -c "$T/client.json" >"$T/client.log" 2>&1 & CPID=$!
  sleep 1
  kill -0 "$CPID" 2>/dev/null || { wait "$CPID" 2>/dev/null || true; CPID=""; return 1; }
  local result=0
  curl --fail --silent --show-error --max-time 20 --socks5-hostname "127.0.0.1:$port" https://www.cloudflare.com/cdn-cgi/trace >"$T/trace" 2>"$T/curl.log" || result=1
  kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true; CPID=""
  return "$result"
}
need_cmd sing-box
VERIFIED=0
for _ in $(seq 1 6); do
  if ws_test "$WS_UUID"; then VERIFIED=1; break; fi
  sleep 3
done
[ "$VERIFIED" = 1 ] || die "public TLS/WS authentication failed; state remains not ready"
ws_test "$(cat /proc/sys/kernel/random/uuid)" && die "incorrect credentials unexpectedly succeeded"
ws_test "$WS_UUID" || die "correct credentials failed on final recheck"
# AI route must reach WARP through this exact WS node. No destructive WARP fault injection.
# Generic route parity is covered by offline tests; AI live egress remains a separate acceptance step.
jq --arg h "$WS_HOST" --arg bi "$BI" --arg ti "$TI" '.hostname=$h|.backend_invocation=$bi|.tunnel_invocation=$ti|.ready=true' "$WS_DIR/state.json" > "$T/state.json"
install -m 600 "$T/state.json" "$WS_DIR/state.json"
log "WS public authentication passed. Services are NOT enabled at boot and do not auto-restart."
[ "$WS_MODE" != quick ] || warn "TEMP: test/development only, no uptime guarantee, <=200 in-flight requests; restart changes hostname. Re-verify and regenerate subscriptions."

SUCCESS=1
