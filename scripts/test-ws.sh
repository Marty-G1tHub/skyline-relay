#!/usr/bin/env bash
# shellcheck disable=SC2034
# Offline policy/WS/upgrade tests. No service writes or public tunnel creation.
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
export PATH="$PATH:/home/box/bin"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export EDGE_DIR="$T/primary" WS_DIR="$T/ws"
mkdir -p "$EDGE_DIR" "$WS_DIR" "$T/bin"
# shellcheck source=lib/common.sh
. lib/common.sh
# shellcheck source=lib/ws.sh
. lib/ws.sh
SERVER_IP=203.0.113.10; HY2_PASSWORD=TESTPASSWORD; SSH_PORT=40022; GOOGLE_VIA_WARP=1
resolve_params
WS_MODE=quick; WS_HOST=example.trycloudflare.com; WS_UUID=$(cat /proc/sys/kernel/random/uuid); WS_PATH=/test-path; WS_PORT=18080
ws_server > "$T/server.json"
xray run -test -config "$T/server.json" > "$T/xray.log" 2>&1
jq -e '.inbounds|length==1 and .[0].listen=="127.0.0.1" and .[0].protocol=="vless" and .[0].streamSettings.network=="ws" and .[0].streamSettings.security=="none" and (.[0].settings.clients[0]|has("flow")|not)' "$T/server.json" >/dev/null
# Route/outbound parity includes Google, WARP fail-closed, private protection and static SOCKS.
render_xray_config | jq -S '{outbounds,routing:(.routing|.rules|=map(del(.inboundTag)))}' > "$T/main-route"
jq -S '{outbounds,routing:(.routing|.rules|=map(del(.inboundTag)))}' "$T/server.json" > "$T/ws-route"
cmp "$T/main-route" "$T/ws-route"
GOOGLE_VIA_WARP=0 STATIC_SOCKS_HOST=127.0.0.1 STATIC_SOCKS_PORT=1080 ws_server > "$T/static.json"
jq -e '[.outbounds[]|select(.tag=="static-socks")]|length==1' "$T/static.json" >/dev/null
WS_NAME=VLESS-WS-QUICK-TEMP ws_outbound | jq '{outbounds:[.]}' > "$T/client.json"
sing-box check -c "$T/client.json" > "$T/singbox.log" 2>&1
jq -e '.outbounds[0]|.tls.enabled==true and (.tls|has("insecure")|not) and (has("flow")|not) and .transport.type=="ws"' "$T/client.json" >/dev/null
# Mock only systemd readiness, never launch/install services in regression tests.
cat > "$T/bin/systemctl" <<'MOCK'
#!/bin/bash
case "$1" in is-active) exit "${MOCK_INACTIVE:-0}";; show) echo "${MOCK_INVOCATION:-current}";; *) exit 1;; esac
MOCK
chmod +x "$T/bin/systemctl"; export PATH="$T/bin:$PATH"
jq -n --arg u "$WS_UUID" '{mode:"quick",hostname:"example.trycloudflare.com",uuid:$u,path:"/test-path",port:18080,ready:true,backend_invocation:"current",tunnel_invocation:"current"}' > "$WS_DIR/state.json"
ws_ready
if MOCK_INVOCATION=restarted ws_ready; then echo 'FAIL: stale invocation accepted'; exit 1; fi
if MOCK_INACTIVE=1 ws_ready; then echo 'FAIL: stopped service accepted'; exit 1; fi
./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --out "$T/clients" --quiet
jq -e '[.outbounds[].type]==["hysteria2","vless"] and .outbounds[1].tag=="VLESS-WS-QUICK-TEMP"' "$T/clients/singbox.json" >/dev/null
grep -q 'TEMP:' "$T/clients/openclash.yaml"
grep -q 'security=tls.*type=ws' "$T/clients/hy2.txt"
MOCK_INVOCATION=restarted ./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --out "$T/stale" --quiet > "$T/stale.log" 2>&1
jq -e '[.outbounds[].type]==["hysteria2"]' "$T/stale/singbox.json" >/dev/null
# Domain mode is equally strict about TLS and never implicitly creates a domain/account.
jq '.mode="domain"|.hostname="proxy.example.com"' "$WS_DIR/state.json" > "$T/domain.json"; cp "$T/domain.json" "$WS_DIR/state.json"
ws_ready
./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --provider Test --out "$T/domain-clients" --quiet
jq -e '.outbounds[1]|.tag=="Test-VLESS-WS" and .tls.server_name=="proxy.example.com"' "$T/domain-clients/singbox.json" >/dev/null
# Render-only setup never writes primary state or opens a listener.
rm "$WS_DIR/state.json"
./tools/ws-backup.sh --mode quick --render-dir "$T/render" > "$T/render.log" 2>&1
[ ! -e "$EDGE_DIR/state.env" ] && [ ! -e "$WS_DIR/state.json" ]
! grep -qE 'Restart=(always|on-failure)|WantedBy=' "$T/render/skyline-quick.service"
! grep -qE 'Restart=(always|on-failure)|WantedBy=' "$T/render/skyline-ws.service"
# New defaults and old state: use actual installer dry-run, not only textual assertions.
EDGE_DIR_DRY="$T/fresh" ./deploy-edge.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/new" > "$T/fresh.log" 2>&1
[ ! -e "$T/new/etc/sing-box-reality/config.json" ]
grep -q "TLS/WS backup=quick; REALITY=0" "$T/fresh.log"
mkdir -p "$T/existing"
printf 'REALITY_ENABLE=1\nHOP_RANGE=\nFALLBACK_PORT=\n' > "$T/existing/state.env"
cp "$T/existing/state.env" "$T/state-before"
EDGE_DIR_DRY="$T/existing" ./deploy-edge.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/upgrade" > "$T/upgrade.log" 2>&1
grep -q "TLS/WS backup=off; REALITY=1" "$T/upgrade.log"
[ -s "$T/upgrade/etc/sing-box-reality/config.json" ]; cmp "$T/state-before" "$T/existing/state.env"
! grep -q redirect "$T/upgrade/etc/nftables.conf"
# Old state without new WS flag must resolve off (no automatic adoption or installation).
( unset WS_BACKUP_MODE REALITY_ENABLE; EDGE_DIR="$T/existing"; STATE_FILE="$EDGE_DIR/state.env"; load_state; resolve_params; [ "$WS_BACKUP_MODE" = off ]; [ "$REALITY_ENABLE" = 1 ]; )
mkdir -p "$T/existing-off"
printf 'REALITY_ENABLE=0\nWS_BACKUP_MODE=off\n' > "$T/existing-off/state.env"
cp "$T/existing-off/state.env" "$T/off-before"
EDGE_DIR_DRY="$T/existing-off" ./deploy-edge.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/off" > "$T/off.log" 2>&1
[ ! -e "$T/off/etc/sing-box-reality/config.json" ]; cmp "$T/off-before" "$T/existing-off/state.env"
if ./deploy-edge.sh --dry-run --ws-backup reality --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/invalid" > "$T/invalid.log" 2>&1; then
  echo 'FAIL: WS mode must not silently become REALITY'; exit 1
fi
if ./deploy-edge.sh --dry-run --ws-backup domain --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/no-domain" > "$T/no-domain.log" 2>&1; then
  echo 'FAIL: formal mode without domain accepted'; exit 1
fi
echo 'PASS: WS render/config, routing parity, strict clients, invocation freshness, Quick/domain modes, old-state preservation'
