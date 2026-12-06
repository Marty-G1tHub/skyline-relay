#!/usr/bin/env bash
# shellcheck disable=SC2034
# 离线策略、WS与升级测试，不写入主机服务、不创建公网隧道。
set -Eeuo pipefail
trap 'printf "失败：WS回归第%s行\n" "$LINENO" >&2' ERR
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
export PATH="$PATH:/home/box/bin"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export SKYLINE_DIR="$T/primary" WS_DIR="$T/ws"
mkdir -p "$SKYLINE_DIR" "$WS_DIR" "$T/bin"
# shellcheck source=lib/common.sh
. lib/common.sh
# shellcheck source=lib/ws.sh
. lib/ws.sh
SERVER_IP=203.0.113.10; HY2_PASSWORD=TESTPASSWORD; SSH_PORT=40022; GOOGLE_VIA_WARP=1; IPV4_ONLY_DIRECT=on
resolve_params
WS_MODE=quick; WS_HOST=example.trycloudflare.com; WS_UUID=$(cat /proc/sys/kernel/random/uuid); WS_PATH=/test-path; WS_PORT=18080
ws_server > "$T/server.json"
sing-box check -c "$T/server.json" > "$T/sb-ws.log" 2>&1
jq -e '.inbounds|length==1 and .[0].listen=="127.0.0.1" and .[0].type=="vless" and .[0].transport.type=="ws" and (.[0].users[0]|has("flow")|not)' "$T/server.json" >/dev/null
# 路由及出站一致性涵盖 Google 分层出口、WARP fail-closed、私网保护及固定 SOCKS。
render_singbox_config | jq -S '{outbounds,route}' > "$T/main-route"
jq -S '{outbounds,route}' "$T/server.json" > "$T/ws-route"
cmp "$T/main-route" "$T/ws-route"
GOOGLE_VIA_WARP=0 GEMINI_EXIT=direct GOOGLE_EXIT=direct TRANSLATE_EXIT=inherit STATIC_SOCKS_HOST=127.0.0.1 STATIC_SOCKS_PORT=1080 ws_server > "$T/static.json"
jq -e '[.outbounds[]|select(.tag=="static-socks")]|length==1' "$T/static.json" >/dev/null
WS_NAME=VLESS-WS-QUICK-TEMP ws_outbound | jq '{outbounds:[.]}' > "$T/client.json"
sing-box check -c "$T/client.json" > "$T/singbox.log" 2>&1
jq -e '.outbounds[0]|.tls.enabled==true and (.tls|has("insecure")|not) and (has("flow")|not) and .transport.type=="ws"' "$T/client.json" >/dev/null
# 只模拟systemd就绪状态，不启动或安装主机服务。
cat > "$T/bin/systemctl" <<'MOCK'
#!/bin/bash
cmd="$1"; shift || true
unit="${@: -1}"
case "$cmd" in
  is-active)
    case "$unit" in
      skyline-box.service|skyline-box) exit "${MOCK_BOX_INACTIVE:-${MOCK_INACTIVE:-0}}";;
      skyline-quick.service|skyline-quick) exit "${MOCK_QUICK_INACTIVE:-${MOCK_INACTIVE:-0}}";;
      *) exit "${MOCK_INACTIVE:-0}";;
    esac;;
  show)
    unit="$1"
    case "$unit" in
      skyline-box.service|skyline-box) echo "${MOCK_BOX_INVOCATION:-${MOCK_INVOCATION:-current}}";;
      skyline-quick.service|skyline-quick) echo "${MOCK_QUICK_INVOCATION:-${MOCK_INVOCATION:-current}}";;
      *) echo "${MOCK_INVOCATION:-current}";;
    esac;;
  *) exit 1;;
esac
MOCK
chmod +x "$T/bin/systemctl"; export PATH="$T/bin:$PATH"
jq -n --arg u "$WS_UUID" '{mode:"quick",hostname:"example.trycloudflare.com",uuid:$u,path:"/test-path",port:18080,ready:true,backend_invocation:"current",tunnel_invocation:"current"}' > "$WS_DIR/state.json"
ws_ready
if MOCK_INVOCATION=restarted ws_ready; then echo '失败：过期服务实例未被拒绝'; exit 1; fi
if MOCK_INACTIVE=1 ws_ready; then echo '失败：已停服务未被拒绝'; exit 1; fi
# --backend main：主进程 skyline-box 重启导致 InvocationID 变化时，只要 ws-backup 入站匹配且在运行，ws_ready() 必须仍通过；
# 但 UUID/path/port 漂移、skyline-box 停止、或 quick 模式下 skyline-quick 重启则必须拒绝。
WS_UUID="$WS_UUID" WS_PATH=/test-path WS_PORT=18080 WS_BACKUP_MODE=domain WS_HOSTNAME=proxy.example.com render_singbox_config > "$T/main-sb.json"
export WS_MAIN_CONFIG="$T/main-sb.json"
jq -n --arg u "$WS_UUID" '{mode:"domain",hostname:"proxy.example.com",uuid:$u,path:"/test-path",port:18080,ready:true,backend_unit:"skyline-box.service",backend_invocation:"old-box-id",tunnel_invocation:""}' > "$WS_DIR/state.json"
MOCK_BOX_INVOCATION=new-box-id ws_ready
MOCK_BOX_INVOCATION=new-box-id ./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --out "$T/main-domain-clients" --quiet
jq -e '[.outbounds[].type]==["hysteria2","vless"] and .outbounds[1].tag=="VLESS-WS"' "$T/main-domain-clients/singbox.json" >/dev/null
jq -n --arg u "$WS_UUID" '{mode:"quick",hostname:"example.trycloudflare.com",uuid:$u,path:"/test-path",port:18080,ready:true,backend_unit:"skyline-box.service",backend_invocation:"old-box-id",tunnel_invocation:"current"}' > "$WS_DIR/state.json"
MOCK_BOX_INVOCATION=new-box-id MOCK_QUICK_INVOCATION=current ws_ready
if MOCK_BOX_INVOCATION=new-box-id MOCK_QUICK_INVOCATION=restarted ws_ready; then echo '失败：--backend main + quick 下隧道重启未被拒绝'; exit 1; fi
if MOCK_BOX_INACTIVE=1 ws_ready; then echo '失败：skyline-box 未运行时未被拒绝'; exit 1; fi
jq '(.inbounds[]|select(.tag=="ws-backup")|.users[0].uuid)="00000000-0000-4000-8000-000000000099"' "$T/main-sb.json" > "$T/main-bad-uuid.json"
if WS_MAIN_CONFIG="$T/main-bad-uuid.json" ws_ready; then echo '失败：main 配置 WS UUID 漂移未被拒绝'; exit 1; fi
jq '(.inbounds[]|select(.tag=="ws-backup")|.transport.path)="/other"' "$T/main-sb.json" > "$T/main-bad-path.json"
if WS_MAIN_CONFIG="$T/main-bad-path.json" ws_ready; then echo '失败：main 配置 WS path 漂移未被拒绝'; exit 1; fi
jq '(.inbounds[]|select(.tag=="ws-backup")|.listen_port)=18081' "$T/main-sb.json" > "$T/main-bad-port.json"
if WS_MAIN_CONFIG="$T/main-bad-port.json" ws_ready; then echo '失败：main 配置 WS port 漂移未被拒绝'; exit 1; fi
unset WS_MAIN_CONFIG
# 还原 sidecar 用例以测试 quick 客户端与过期实例
jq -n --arg u "$WS_UUID" '{mode:"quick",hostname:"example.trycloudflare.com",uuid:$u,path:"/test-path",port:18080,ready:true,backend_invocation:"current",tunnel_invocation:"current"}' > "$WS_DIR/state.json"
./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --out "$T/clients" --quiet
jq -e '[.outbounds[].type]==["hysteria2","vless"] and .outbounds[1].tag=="VLESS-WS-QUICK-TEMP"' "$T/clients/singbox.json" >/dev/null
grep -q '临时测试隧道' "$T/clients/openclash.yaml"
grep -q '^  - DOMAIN,example.trycloudflare.com,DIRECT$' "$T/clients/openclash.yaml"
loop=$(grep -n '^  - DOMAIN,example.trycloudflare.com,DIRECT$' "$T/clients/openclash.yaml" | cut -d: -f1)
quic=$(grep -n '^  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT$' "$T/clients/openclash.yaml" | cut -d: -f1)
[ -n "$loop" ] && [ -n "$quic" ] && [ "$loop" -lt "$quic" ]
! grep -A30 '^  - name: AUTO$' "$T/clients/openclash.yaml" | grep -q 'VLESS-WS'
grep -q 'security=tls.*type=ws' "$T/clients/hy2.txt"
MOCK_INVOCATION=restarted ./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --out "$T/stale" --quiet > "$T/stale.log" 2>&1
jq -e '[.outbounds[].type]==["hysteria2"]' "$T/stale/singbox.json" >/dev/null
# 正式域名模式同样严格验证TLS，不会隐式创建域名或账号。
jq '.mode="domain"|.hostname="proxy.example.com"' "$WS_DIR/state.json" > "$T/domain.json"; cp "$T/domain.json" "$WS_DIR/state.json"
ws_ready
./gen-clients.sh --server-ip 203.0.113.10 --hy2-password TESTPASSWORD --provider Test --out "$T/domain-clients" --quiet
jq -e '.outbounds[1]|.tag=="Test-VLESS-WS" and .tls.server_name=="proxy.example.com"' "$T/domain-clients/singbox.json" >/dev/null
# 只读渲染不写主栈状态，也不创建监听。
rm "$WS_DIR/state.json"
./tools/ws-backup.sh --mode quick --render-dir "$T/render" > "$T/render.log" 2>&1
[ ! -e "$SKYLINE_DIR/state.env" ] && [ ! -e "$WS_DIR/state.json" ]
! grep -qE 'Restart=(always|on-failure)|WantedBy=' "$T/render/skyline-quick.service"
! grep -qE 'Restart=(always|on-failure)|WantedBy=' "$T/render/skyline-ws.service"
# 通过实际安装器只读渲染核对新默认和旧字段，不只检查文字。
env -i PATH="$PATH" HOME="${HOME:-/tmp}" LANG="${LANG:-C.UTF-8}"   SKYLINE_DIR_DRY="$T/fresh" ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/new" > "$T/fresh.log" 2>&1
jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==0' "$T/new/usr/local/etc/sing-box/config.json" >/dev/null
grep -q "TLS/WS备用=quick; REALITY=0" "$T/fresh.log"
mkdir -p "$T/existing"
printf 'REALITY_ENABLE=1\nHOP_RANGE=\nFALLBACK_PORT=\n' > "$T/existing/state.env"
cp "$T/existing/state.env" "$T/state-before"
SKYLINE_DIR_DRY="$T/existing" ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/upgrade" > "$T/upgrade.log" 2>&1
grep -q "TLS/WS备用=off; REALITY=1" "$T/upgrade.log"
jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==1' "$T/upgrade/usr/local/etc/sing-box/config.json" >/dev/null
cmp "$T/state-before" "$T/existing/state.env"
! grep -q redirect "$T/upgrade/etc/nftables.conf"
# 缺少新WS字段的旧状态保持关闭，不自动收编或安装。
( unset WS_BACKUP_MODE REALITY_ENABLE; SKYLINE_DIR="$T/existing"; STATE_FILE="$SKYLINE_DIR/state.env"; load_state; resolve_params; [ "$WS_BACKUP_MODE" = off ]; [ "$REALITY_ENABLE" = 1 ]; )
mkdir -p "$T/existing-off"
printf 'REALITY_ENABLE=0\nWS_BACKUP_MODE=off\n' > "$T/existing-off/state.env"
cp "$T/existing-off/state.env" "$T/off-before"
SKYLINE_DIR_DRY="$T/existing-off" ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/off" > "$T/off.log" 2>&1
jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==0' "$T/off/usr/local/etc/sing-box/config.json" >/dev/null
cmp "$T/off-before" "$T/existing-off/state.env"
if ./deploy-skyline.sh --dry-run --ws-backup reality --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/invalid" > "$T/invalid.log" 2>&1; then
  echo '失败：WS模式不能静默变为REALITY'; exit 1
fi
if ./deploy-skyline.sh --dry-run --ws-backup domain --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/no-domain" > "$T/no-domain.log" 2>&1; then
  echo '失败：无域名的正式模式未被拒绝'; exit 1
fi
echo '通过：WS渲染及配置、路由一致性、严格客户端、实例新鲜度、临时及正式模式、旧状态保持'
