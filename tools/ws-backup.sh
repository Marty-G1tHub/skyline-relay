#!/usr/bin/env bash
# 新增回环 VLESS/WS 备用：默认独立 sidecar（不重启主进程）；--backend main 写入主进程。
# --mode quick|domain [--hostname proxy.example.com] [--port 18080]
# --render-dir DIR只渲染，不下载或启动服务；--verify重新核验就绪状态。
# domain模式要求事先配置获授权的HTTPS/CDN入口，转发至回环后端。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."
# shellcheck source=lib/common.sh
. lib/common.sh
# shellcheck source=lib/ws.sh
. lib/ws.sh
WS_MODE=quick; WS_HOST=""; WS_PORT=18080; RENDER=""; VERIFY=0; WS_BACKEND_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) WS_MODE="$2"; shift 2;;
    --hostname) WS_HOST="$2"; shift 2;;
    --port) WS_PORT="$2"; shift 2;;
    --render-dir) RENDER="$2"; shift 2;;
    --backend) WS_BACKEND_ARG="$2"; shift 2;;
    --verify) VERIFY=1; shift;;
    -h|--help) printf '%s\n' 'tools/ws-backup.sh --mode quick|domain [--hostname HOST] [--port N] [--backend main|sidecar] [--render-dir DIR] [--verify]'; exit 0;;
    *) die "未知参数： $1";;
  esac
done
umask 077
load_state
[ -n "$RENDER" ] || require_managed_install
[ -n "$RENDER" ] && { SERVER_IP="${SERVER_IP:-203.0.113.10}"; HY2_PASSWORD="${HY2_PASSWORD:-TESTPASSWORD}"; }
resolve_params
if [ -n "${WS_BACKEND_ARG:-}" ]; then
  WS_BACKEND="$WS_BACKEND_ARG"
else
  WS_BACKEND=sidecar
fi
case "$WS_BACKEND" in
  main|sidecar) ;;
  *) die "--backend 只能是 main|sidecar";;
esac
WS_UUID="${WS_UUID:-$(cat /proc/sys/kernel/random/uuid)}"; WS_PATH="${WS_PATH:-/$(rand_hex 12)}"
if [ -r "$WS_DIR/state.json" ]; then
  WS_MODE=$(jq -r .mode "$WS_DIR/state.json"); WS_HOST=$(jq -r .hostname "$WS_DIR/state.json")
  WS_UUID=$(jq -r .uuid "$WS_DIR/state.json"); WS_PATH=$(jq -r .path "$WS_DIR/state.json"); WS_PORT=$(jq -r .port "$WS_DIR/state.json")
  [ "$VERIFY" = 1 ] || die "WS状态已存在，请用--verify；没有更改任何服务"
fi
ws_validate
if [ "$WS_MODE" = domain ]; then
  [[ "$WS_HOST" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "$WS_HOST" == *.* ]] || die "domain模式必须指定--hostname"
fi
T=$(mktemp -d); CPID=""; NEW_STARTED=0; SUCCESS=0
cleanup() { if [ "$NEW_STARTED" = 1 ] && [ "$SUCCESS" = 0 ]; then systemctl stop skyline-quick.service skyline-ws.service >/dev/null 2>&1 || true; fi; [ -z "$CPID" ] || { kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true; }; rm -rf "$T"; }
trap cleanup EXIT
ws_server > "$T/config.json"
sing-box check -c "$T/config.json" >"$T/check.log" 2>&1 || die "WS 的 sing-box 配置校验失败"
if grep -qi deprecated "$T/check.log"; then cat "$T/check.log" >&2; die "WS 的 sing-box 配置出现 deprecated 警告"; fi
render_tpl templates/skyline-ws.service.tpl > "$T/skyline-ws.service"
render_tpl templates/skyline-quick.service.tpl > "$T/skyline-quick.service"
if [ -n "$RENDER" ]; then
  mkdir -p "$RENDER"; chmod 700 "$RENDER"
  cp "$T/config.json" "$T/skyline-ws.service" "$RENDER/"
  [ "$WS_MODE" != quick ] || cp "$T/skyline-quick.service" "$RENDER/"
  exit 0
fi
need_cmd sing-box; need_cmd python3
[ "$(id -u)" = 0 ] || die "需要root权限"
[ -d /run/systemd/system ] || die "需要运行中的systemd"
case "$(uname -m)" in x86_64|amd64) ;; *) die "只支持已固定校验值的amd64二进制";; esac
getent passwd xray >/dev/null || die "需要已有主栈的xray用户"
mkdir -p "$WS_DIR"; chmod 700 "$WS_DIR"
# 网络核验前先取消旧就绪标记；--verify不修改服务单元，也不启动服务。
if [ "$VERIFY" = 1 ]; then
  jq '.ready=false' "$WS_DIR/state.json" > "$T/state.json"; install -m 600 "$T/state.json" "$WS_DIR/state.json"
else
  if [ "$WS_BACKEND" = main ]; then
    systemctl is-active --quiet skyline-box.service || die "主进程 skyline-box 未运行，无法把 WS 作为主进程入站验收"
    ss -Hltn "sport = :$WS_PORT" | grep -q . || die "主进程没有在回环 $WS_PORT 上监听 WS"
    if [ "$WS_MODE" = quick ]; then
      [ ! -e /etc/systemd/system/skyline-quick.service ] || die "服务单元已存在，拒绝接管： skyline-quick.service"
      curl -fsSL --retry 2 -o "$T/cloudflared" "$CLOUDFLARED_URL_AMD64"
      [ "$(sha256sum "$T/cloudflared" | cut -d' ' -f1)" = "$CLOUDFLARED_BIN_SHA256_AMD64" ] || die "cloudflared校验值不符"
      install -d -m 755 /usr/local/lib/skyline-relay
      install -m 755 "$T/cloudflared" /usr/local/lib/skyline-relay/cloudflared
      install -m 644 "$T/skyline-quick.service" /etc/systemd/system/skyline-quick.service
    fi
    jq -n --arg m "$WS_MODE" --arg h "$WS_HOST" --arg u "$WS_UUID" --arg p "$WS_PATH" --argjson port "$WS_PORT" \
      '{mode:$m,hostname:$h,uuid:$u,path:$p,port:$port,ready:false,backend_unit:"skyline-box.service"}' > "$WS_DIR/state.json"
    systemctl daemon-reload
    NEW_STARTED=1
    [ "$WS_MODE" != quick ] || systemctl start skyline-quick.service
  else
    for unit in skyline-ws.service skyline-quick.service; do
      [ ! -e "/etc/systemd/system/$unit" ] || die "服务单元已存在，拒绝接管： $unit"
    done
    [ ! -e /etc/skyline-ws ] || die "后端配置已存在，拒绝接管"
    ss -Hltn "sport = :$WS_PORT" | grep -q . && die "回环端口已占用"
    if [ "$WS_MODE" = quick ]; then
      curl -fsSL --retry 2 -o "$T/cloudflared" "$CLOUDFLARED_URL_AMD64"
      [ "$(sha256sum "$T/cloudflared" | cut -d' ' -f1)" = "$CLOUDFLARED_BIN_SHA256_AMD64" ] || die "cloudflared校验值不符"
      install -d -m 755 /usr/local/lib/skyline-relay
      install -m 755 "$T/cloudflared" /usr/local/lib/skyline-relay/cloudflared
    fi
    install -d -m 750 -o root -g xray /etc/skyline-ws
    install -m 640 -o root -g xray "$T/config.json" /etc/skyline-ws/config.json
    install -m 644 "$T/skyline-ws.service" /etc/systemd/system/skyline-ws.service
    [ "$WS_MODE" != quick ] || install -m 644 "$T/skyline-quick.service" /etc/systemd/system/skyline-quick.service
    jq -n --arg m "$WS_MODE" --arg h "$WS_HOST" --arg u "$WS_UUID" --arg p "$WS_PATH" --argjson port "$WS_PORT" \
      '{mode:$m,hostname:$h,uuid:$u,path:$p,port:$port,ready:false,backend_unit:"skyline-ws.service"}' > "$WS_DIR/state.json"
    systemctl daemon-reload
    NEW_STARTED=1
    systemctl start skyline-ws.service
    [ "$WS_MODE" != quick ] || systemctl start skyline-quick.service
  fi
fi
WS_BACKEND_UNIT=$(jq -r '.backend_unit // "skyline-ws.service"' "$WS_DIR/state.json")
systemctl is-active --quiet "$WS_BACKEND_UNIT" || die "WS后端没有运行"
BI=$(systemctl show "$WS_BACKEND_UNIT" -p InvocationID --value); TI=""
if [ "$WS_MODE" = quick ]; then
  systemctl is-active --quiet skyline-quick.service || die "临时隧道已停止，不输出旧域名"
  TI=$(systemctl show skyline-quick.service -p InvocationID --value)
  for _ in $(seq 1 30); do
    WS_HOST=$(journalctl --no-pager -o cat "_SYSTEMD_INVOCATION_ID=$TI" | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | cut -d/ -f3 | sort -u)
    [ -n "$WS_HOST" ] && break
    sleep 2
  done
  [[ "$WS_HOST" =~ ^[a-z0-9-]+\.trycloudflare\.com$ ]] || die "未取得当前服务实例的唯一临时域名"
fi
# 通过实际公网入口核验TLS、WS、VLESS认证及HTTPS数据面，禁止跳过TLS校验。
ws_test() {
  local uuid="$1" port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  WS_NAME=verify ws_outbound | jq --arg u "$uuid" --argjson p "$port" \
    '{log:{level:"error"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$p}],outbounds:[. + {uuid:$u}]}' > "$T/client.json"
  sing-box run -c "$T/client.json" >"$T/client.log" 2>&1 & CPID=$!
  sleep 1
  kill -0 "$CPID" 2>/dev/null || { wait "$CPID" 2>/dev/null || true; CPID=""; return 1; }
  local result=0
  curl --noproxy "" --fail --silent --show-error --max-time 20 --socks5-hostname "127.0.0.1:$port" https://www.cloudflare.com/cdn-cgi/trace >"$T/trace" 2>"$T/curl.log" || result=1
  kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true; CPID=""
  return "$result"
}
need_cmd sing-box
VERIFIED=0
for _ in $(seq 1 6); do
  if ws_test "$WS_UUID"; then VERIFIED=1; break; fi
  sleep 3
done
[ "$VERIFIED" = 1 ] || die "公网TLS/WS认证失败，状态保持未就绪"
ws_test "$(cat /proc/sys/kernel/random/uuid)" && die "错误凭据竟然通过，拒绝标记就绪"
ws_test "$WS_UUID" || die "最终复测正确凭据失败"
# AI出口仍需通过同一节点单独验收；不在这里执行影响主力的WARP故障注入。
# 离线测试覆盖路由一致性，AI真实出口验收必须另行执行。
jq --arg h "$WS_HOST" --arg bi "$BI" --arg ti "$TI" '.hostname=$h|.backend_invocation=$bi|.tunnel_invocation=$ti|.ready=true' "$WS_DIR/state.json" > "$T/state.json"
install -m 600 "$T/state.json" "$WS_DIR/state.json"
log "WS公网认证已通过；服务没有开机自启，也不会自动重启。"
[ "$WS_MODE" != quick ] || warn "TEMP：仅供测试或开发，无可用性保证，最多200个在途请求；重启可能换域名，必须重新核验并生成订阅。"

SUCCESS=1
