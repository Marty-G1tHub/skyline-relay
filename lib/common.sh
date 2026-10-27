#!/usr/bin/env bash
# skyline-relay 公共库：日志、状态、模板渲染、校验。被 deploy-edge.sh / gen-clients.sh / verify-edge.sh / tools/* source。
# shellcheck shell=bash disable=SC2034
[ -n "${EDGE_COMMON_LOADED:-}" ] && return 0
EDGE_COMMON_LOADED=1

KIT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
TPL_DIR="$KIT_DIR/templates"
EDGE_DIR="${EDGE_DIR:-/root/edge}"
STATE_FILE="$EDGE_DIR/state.env"       # 非秘密参数（端口/域名/IP）
SECRETS_FILE="$EDGE_DIR/secrets"       # 秘密（600）：HY2_PASSWORD / SUB_TOKEN / STATIC_SOCKS_PASS

# shellcheck source=/dev/null
. "$KIT_DIR/config/versions.env"

# ---------- 日志 ----------
_c() { [ -t 2 ] && printf '\033[%sm' "$1" || true; }
log()  { printf '%s[edge]%s %s\n' "$(_c 36)" "$(_c 0)" "$*" >&2; }
step() { printf '\n%s==> %s%s\n' "$(_c 1)" "$*" "$(_c 0)" >&2; }
warn() { printf '%s[warn]%s %s\n' "$(_c 33)" "$(_c 0)" "$*" >&2; }
die()  { printf '%s[FATAL]%s %s\n' "$(_c 31)" "$(_c 0)" "$*" >&2; exit 1; }

# ---------- 参数优先级: 命令行 > 环境变量 > state/secrets > 默认 ----------
STATE_VARS="SERVER_IP DOMAIN SSH_PORT HY2_PORT FALLBACK_PORT SSH_CLOSED ACME_EMAIL WITH_SUB STATIC_SOCKS_HOST STATIC_SOCKS_PORT STATIC_SOCKS_USER NODE_NAME PROVIDER_NAME UP_MBPS DOWN_MBPS MASQ_MODE MASQ_URL ACCESS_LOG HOP_RANGE REALITY_ENABLE REALITY_DEST REALITY_PUBLIC_KEY AI_IP_RULES AUTO_UPDATES CERT_ALERT_DAYS KEY_ONLY EXTRA_TCP_PORTS EXTRA_UDP_PORTS REALITY_PORT GOOGLE_VIA_WARP"
SECRET_VARS="HY2_PASSWORD SUB_TOKEN STATIC_SOCKS_PASS REALITY_UUID REALITY_PRIVATE_KEY REALITY_SHORT_ID"

load_state() {
  local v saved=""
  for v in $STATE_VARS $SECRET_VARS; do
    if [ -n "${!v+x}" ]; then saved+="$v "; eval "_keep_$v=\${$v}"; fi
  done
  # shellcheck source=/dev/null
  [ -r "$STATE_FILE" ] && . "$STATE_FILE"
  # shellcheck source=/dev/null
  [ -r "$SECRETS_FILE" ] && . "$SECRETS_FILE"
  for v in $saved; do eval "$v=\${_keep_$v}"; done
  return 0
}

_write_kv() { # file mode var...
  local f="$1" mode="$2"; shift 2
  local tmp; tmp=$(mktemp "$f.XXXXXX")
  { echo "# managed by skyline-relay; do not commit"; for v in "$@"; do printf '%s=%q\n' "$v" "${!v-}"; done; } > "$tmp"
  chmod "$mode" "$tmp"; mv -f "$tmp" "$f"
}
save_state() {
  mkdir -p "$EDGE_DIR"; chmod 755 "$EDGE_DIR"
  # shellcheck disable=SC2086
  _write_kv "$STATE_FILE" 600 $STATE_VARS
  # shellcheck disable=SC2086
  _write_kv "$SECRETS_FILE" 600 $SECRET_VARS
}

# ---------- 小工具 ----------
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"; }
is_valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_private_ip() { [[ "$1" =~ ^(10\.|127\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; }
rand_hex() { openssl rand -hex "$1"; }
rand_token() { openssl rand -base64 24 | tr '+/' '-_' | tr -d '=\n'; }   # 32 字符，192 bit

detect_server_ip() {
  local ip=""
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}') || true
  if [ -z "$ip" ] || is_private_ip "$ip"; then
    ip=$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || curl -4fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)
  fi
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  echo "$ip"
}

pick_random_ssh_port() {
  local p tries=0
  while [ $tries -lt 50 ]; do
    p=$(shuf -i 20000-59999 -n1)
    case "$p" in 24443|40000|443|22) tries=$((tries+1)); continue;; esac
    if [[ "${HOP_RANGE:-}" =~ ^([0-9]+)-([0-9]+)$ ]] && [ "$p" -ge "${BASH_REMATCH[1]}" ] && [ "$p" -le "${BASH_REMATCH[2]}" ]; then tries=$((tries+1)); continue; fi
    if command -v ss >/dev/null && ss -Hltn "sport = :$p" 2>/dev/null | grep -q .; then tries=$((tries+1)); continue; fi
    echo "$p"; return 0
  done
  die "找不到空闲的随机高位端口"
}

# ---------- 模板渲染 ----------
# 占位符形如 @@VAR@@。值为空且该行只有占位符 → 整行删除。渲染后仍有 @@X@@ → 失败。
TPL_VARS="HY2_PASSWORD HY2_PORT CERT_DIR DOMAIN SSH_PORT SSH_PORTS_CSV SSH_LEGACY_LINE NFT_SSH_RULES NFT_FALLBACK_RULE NFT_EXTRA_RULES SERVER_IP NODE_NAME CLASH_UP CLASH_DOWN SB_UP SB_DOWN SNI_DIRECT_RULE AI_CLASH_RULE HY2_AUTHORITY SUB_TOKEN SUB_ROOT NFT_HOP_BLOCK CERT_ALERT_DAYS REALITY_DEST CLASH_EXTRA_PROXIES CLASH_EXTRA_NAMES"
render_tpl() { # template-file ; reads variables from environment
  local f="$1" c v val
  [ -r "$f" ] || die "模板不存在: $f"
  c=$(cat "$f"; printf x); c=${c%x}
  for v in $TPL_VARS; do
    [[ "$c" == *"@@$v@@"* ]] || continue
    val="${!v-}"
    if [ -z "$val" ]; then c=${c//@@$v@@/__EDGE_DELETE_LINE__}; else c=${c//@@$v@@/$val}; fi
  done
  c=$(printf '%s' "$c" | grep -v '^[[:space:]]*__EDGE_DELETE_LINE__[[:space:]]*$' || true)
  if printf '%s' "$c" | grep -q '@@[A-Z_0-9]*@@' && [ "${RENDER_KEEP_PLACEHOLDERS:-0}" != 1 ]; then
    die "模板 $f 渲染后仍有未替换占位符: $(printf '%s' "$c" | grep -o '@@[A-Z_0-9]*@@' | sort -u | tr '\n' ' ')"
  fi
  printf '%s\n' "$c"
}

domains_list() { # file -> one domain per line (comments/blank stripped)
  grep -vE '^\s*(#|$)' "$1" | sed 's/[[:space:]]*#.*$//; s/[[:space:]]//g'
}
domains_json_xray() { domains_list "$1" | jq -R '"domain:"+.' | jq -s .; }

# 可选 Google 全家走 WARP（GOOGLE_VIA_WARP=1）：清单 config/google-domains.txt；关闭时输出空数组
google_domains_json() { # $1 = xray|plain
  if [ "${GOOGLE_VIA_WARP:-0}" = 1 ]; then
    if [ "$1" = xray ]; then domains_json_xray "$KIT_DIR/config/google-domains.txt"; else domains_list "$KIT_DIR/config/google-domains.txt" | jq -R . | jq -s .; fi
  else echo '[]'; fi
}

xray_tags() { if [ -n "${FALLBACK_PORT:-}" ]; then echo '["hy2-xr","hy2-xr-tmp"]'; else echo '["hy2-xr"]'; fi; }

# ---------- Xray 配置渲染 ----------
# Hysteria2 伪装：非 HY2 流量(主动探测/浏览器)看到的东西。proxy=反代到真实 HTTP/3 站点；string=固定 404 页；none=不设(Xray 默认空响应)
masq_json() {
  case "${MASQ_MODE:-proxy}" in
    proxy)  jq -n --arg u "${MASQ_URL:-https://www.wikipedia.org}" '{type:"proxy",url:$u,rewriteHost:true}';;
    string) jq -n '{type:"string",content:"<html><head><title>404 Not Found</title></head><body><center><h1>404 Not Found</h1></center><hr><center>nginx</center></body></html>",headers:{"Content-Type":"text/html"},statusCode:404}';;
    none)   echo null;;
    *) die "MASQ_MODE 非法: ${MASQ_MODE}（proxy|string|none）";;
  esac
}
# AI 目的 IP 兜底(可选，AI_IP_RULES=1 且 $EDGE_DIR/ai-ips.txt 非空；由 tools/gen-ai-ips.sh 生成，不入库)：域名规则被绕过(如直连 IP / DoH 解析出的 IP)时仍走 WARP / 阻断 UDP
ai_ips_json() {
  local f="${AI_IPS_FILE:-$EDGE_DIR/ai-ips.txt}"
  if [ "${AI_IP_RULES:-0}" = 1 ]; then
    [ -s "$f" ] || die "AI_IP_RULES=1 但 $f 不存在/为空；先运行 tools/gen-ai-ips.sh"
    domains_list "$f" | jq -R . | jq -s .
  else echo '[]'; fi
}

render_xray_config() { # -> stdout ; 需要 HY2_PASSWORD HY2_PORT DOMAIN [FALLBACK_PORT] [STATIC_SOCKS_*]
  need_cmd jq
  local cert_dir="/etc/xray/certs/$DOMAIN" base
  base=$(CERT_DIR="$cert_dir" RENDER_KEEP_PLACEHOLDERS=1 render_tpl "$TPL_DIR/xray-config.json.tpl")
  printf '%s' "$base" | jq \
    --argjson hy2 "$HY2_PORT" \
    --argjson fb "${FALLBACK_PORT:-null}" \
    --argjson warp "$WARP_SOCKS_PORT" \
    --argjson ai "$(domains_json_xray "$KIT_DIR/config/ai-domains.txt")" \
    --argjson masq "$(masq_json)" \
    --argjson aiip "$(ai_ips_json)" \
    --argjson goog "$(google_domains_json xray)" \
    --arg accesslog "${ACCESS_LOG:-off}" '
      .inbounds[0].port = $hy2
      | (if $masq != null then .inbounds[0].streamSettings.hysteriaSettings.masquerade = $masq else . end)
      | (if $accesslog == "off" then .log.access = "none" else . end)
      | (if $fb != null then .inbounds += [(.inbounds[0] | .tag = "hy2-xr-tmp" | .port = $fb)] else . end)
      | ([.inbounds[].tag]) as $tags
      | .outbounds |= map(if .tag == "warp-official" then .settings.port = $warp else . end)
      | .routing.rules |= map(
          (if .inboundTag == ["@@INBOUND_TAGS@@"] then .inboundTag = $tags else . end)
          | (if .domain == ["@@AI_DOMAINS@@"] then .domain = $ai else . end))
      | (if ($goog | length) > 0 then .routing.rules += [
          {type:"field",inboundTag:$tags,domain:$goog,network:"udp",outboundTag:"block"},
          {type:"field",inboundTag:$tags,domain:$goog,network:"tcp",outboundTag:"warp-official"}] else . end)
      | (if ($aiip | length) > 0 then .routing.rules += [
          {type:"field",inboundTag:$tags,ip:$aiip,network:"udp",outboundTag:"block"},
          {type:"field",inboundTag:$tags,ip:$aiip,network:"tcp",outboundTag:"warp-official"}] else . end)' \
  | xray_apply_static_socks
}

# 把 static-socks 出站 + 规则插入（stdin -> stdout）。无 STATIC_SOCKS_HOST 则原样输出。
xray_apply_static_socks() {
  if [ -z "${STATIC_SOCKS_HOST:-}" ]; then cat; return 0; fi
  jq --arg h "$STATIC_SOCKS_HOST" --argjson p "${STATIC_SOCKS_PORT:?}" \
     --arg u "${STATIC_SOCKS_USER:-}" --arg w "${STATIC_SOCKS_PASS:-}" \
     --argjson d "$(domains_json_xray "$KIT_DIR/config/static-socks-domains.txt")" '
    (.routing.rules[0].inboundTag) as $tags
    | .outbounds += [{tag:"static-socks",protocol:"socks",settings:({address:$h,port:$p} + (if $u != "" then {user:$u,pass:$w} else {} end))}]
    | .routing.rules = ([.routing.rules[0]]
        + [{type:"field",inboundTag:$tags,domain:$d,network:"tcp,udp",outboundTag:"static-socks"}]
        + .routing.rules[1:])'
}

# VLESS+REALITY(TCP $REALITY_PORT，默认 443)：由 **sing-box**（钉死 $SINGBOX_VERSION）提供，unit = sb-reality.service，配置 /etc/sing-box-reality/config.json。
# 为什么不是 Xray：Xray 26.10.21 的 REALITY 服务端会拒绝 sing-box 1.14.4 客户端（手机 NetProxy），参数相同的 Xray 客户端却能过。见 AGENTS.md。
# 路由与 HY2 一致（私网 reject；AI 域名 UDP reject、TCP → WARP；可选 Google 全家同样处理；可选 static-socks；final=direct）。AI 域名清单取自 config/ai-domains.txt。
domains_json_plain() { domains_list "$1" | jq -R . | jq -s .; }   # 纯域名数组(sing-box domain_suffix)
render_reality_config() { # -> stdout ; 需要 REALITY_UUID REALITY_PRIVATE_KEY REALITY_SHORT_ID REALITY_DEST
  need_cmd jq
  : "${REALITY_UUID:?}" "${REALITY_PRIVATE_KEY:?}" "${REALITY_SHORT_ID:?}" "${REALITY_DEST:?}"
  jq -n \
    --arg uuid "$REALITY_UUID" --arg pk "$REALITY_PRIVATE_KEY" --arg sid "$REALITY_SHORT_ID" --arg dest "$REALITY_DEST" \
    --argjson warp "$WARP_SOCKS_PORT" --argjson rport "${REALITY_PORT:-443}" \
    --argjson ai "$(domains_json_plain "$KIT_DIR/config/ai-domains.txt")" \
    --argjson goog "$(google_domains_json plain)" \
    --argjson sd "$(if [ -n "${STATIC_SOCKS_HOST:-}" ]; then domains_json_plain "$KIT_DIR/config/static-socks-domains.txt"; else echo '[]'; fi)" \
    --arg sh "${STATIC_SOCKS_HOST:-}" --argjson sp "${STATIC_SOCKS_PORT:-0}" --arg su "${STATIC_SOCKS_USER:-}" --arg sw "${STATIC_SOCKS_PASS:-}" '
    {
      log: {level:"warn", timestamp:true},
      inbounds: [{
        type:"vless", tag:"reality-in", listen:"::", listen_port:$rport,
        users:[{uuid:$uuid, flow:"xtls-rprx-vision"}],
        tls:{enabled:true, server_name:$dest,
             reality:{enabled:true, handshake:{server:$dest, server_port:443}, private_key:$pk, short_id:[$sid]}}}],
      outbounds: ([
        {type:"direct", tag:"direct"},
        {type:"socks", tag:"warp-official", server:"127.0.0.1", server_port:$warp, version:"5"}]
        + (if $sh != "" then [{type:"socks", tag:"static-socks", server:$sh, server_port:$sp, version:"5"}
              + (if $su != "" then {username:$su, password:$sw} else {} end)] else [] end)),
      route: {
        rules: ([
          {action:"sniff"},
          {ip_is_private:true, action:"reject"}]
          + (if $sh != "" then [{domain_suffix:$sd, outbound:"static-socks"}] else [] end)
          + [
          {domain_suffix:$ai, network:"udp", action:"reject"},
          {domain_suffix:$ai, outbound:"warp-official"}]
          + (if ($goog | length) > 0 then [
          {domain_suffix:$goog, network:"udp", action:"reject"},
          {domain_suffix:$goog, outbound:"warp-official"}] else [] end)),
        final: "direct"}
    }'
}
reality_keygen() { # 生成 REALITY_UUID / REALITY_PRIVATE_KEY / REALITY_PUBLIC_KEY / REALITY_SHORT_ID（仅当缺失；用 openssl，不依赖已安装 xray）
  local tmp
  [ -n "${REALITY_UUID:-}" ] || REALITY_UUID=$(cat /proc/sys/kernel/random/uuid)
  [ -n "${REALITY_SHORT_ID:-}" ] || REALITY_SHORT_ID=$(rand_hex 8)
  if [ -z "${REALITY_PRIVATE_KEY:-}" ] || [ -z "${REALITY_PUBLIC_KEY:-}" ]; then
    need_cmd openssl; tmp=$(mktemp)
    openssl genpkey -algorithm X25519 -out "$tmp" 2>/dev/null || { rm -f "$tmp"; die "openssl 生成 X25519 密钥失败"; }
    REALITY_PRIVATE_KEY=$(openssl pkey -in "$tmp" -outform DER | tail -c 32 | base64 -w0 | tr '+/' '-_' | tr -d '=')
    REALITY_PUBLIC_KEY=$(openssl pkey -in "$tmp" -pubout -outform DER | tail -c 32 | base64 -w0 | tr '+/' '-_' | tr -d '=')
    rm -f "$tmp"
    [ ${#REALITY_PRIVATE_KEY} -eq 43 ] && [ ${#REALITY_PUBLIC_KEY} -eq 43 ] || die "REALITY 密钥长度异常"
  fi
}

# ---------- nftables / fail2ban / sshd 渲染 ----------
# SSH_TRANSITION=1 时额外放行/监听 22（防止切端口时把自己锁在外面）
ssh_ports_csv() { if [ "${SSH_TRANSITION:-0}" = 1 ]; then echo "22,$SSH_PORT"; else echo "$SSH_PORT"; fi; }

render_nftables() {
  local rules fb=""
  rules="    tcp dport $SSH_PORT ct state new accept comment \"ssh\""
  if [ "${SSH_TRANSITION:-0}" = 1 ]; then
    rules+=$'\n'"    tcp dport 22 ct state new accept comment \"ssh-legacy-22 (TRANSITION; removed by deploy-edge.sh --close-ssh22)\""
  fi
  if [ -n "${FALLBACK_PORT:-}" ]; then
    fb="    udp dport $FALLBACK_PORT accept comment \"TEMP hysteria2 fallback - remove after 443 verified from client\""
  fi
  local extra="" ep
  # REALITY 不在 443 时，nft 需要单独放行它的 TCP 端口（443 本来就放行；见 --reality-port）
  if [ "${REALITY_ENABLE:-0}" = 1 ] && [ "${REALITY_PORT:-443}" != 443 ]; then
    extra+="    tcp dport ${REALITY_PORT} ct state new accept comment \"reality (REALITY_PORT)\""
  fi
  for ep in $(echo "${EXTRA_TCP_PORTS:-}" | tr ',' ' '); do
    extra+="${extra:+$'\n'}    tcp dport $ep ct state new accept comment \"extra tcp (EXTRA_TCP_PORTS)\""
  done
  for ep in $(echo "${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do
    extra+="${extra:+$'\n'}    udp dport $ep accept comment \"extra udp (EXTRA_UDP_PORTS)\""
  done
  local hop=""
  if [ -n "${HOP_RANGE:-}" ]; then
    local lo=${HOP_RANGE%-*} hi=${HOP_RANGE#*-}
    hop=$'table inet edge_nat {\n  chain prerouting {\n    type nat hook prerouting priority dstnat; policy accept;\n'
    hop+="    udp dport $lo-$hi counter redirect to :$HY2_PORT comment \"hysteria2 port hopping -> $HY2_PORT\""$'\n  }\n}'
    # 跳跃段内的包被 NAT 改成 HY2_PORT 后，由 input 链的 "udp dport HY2_PORT accept" 放行（dstnat 先于 input）
  fi
  NFT_SSH_RULES="$rules" NFT_FALLBACK_RULE="$fb" NFT_EXTRA_RULES="$extra" NFT_HOP_BLOCK="$hop" render_tpl "$TPL_DIR/nftables.conf.tpl"
}
render_fail2ban() { SSH_PORTS_CSV="$(ssh_ports_csv)" render_tpl "$TPL_DIR/fail2ban-edge.local.tpl"; }
render_sshd_dropin() {
  local legacy=""; [ "${SSH_TRANSITION:-0}" = 1 ] && legacy="Port 22"
  SSH_LEGACY_LINE="$legacy" render_tpl "$TPL_DIR/sshd-10-edge-port.conf.tpl"
}

# ---------- --key-only 安全闸：root 的 authorized_keys 必须至少含一条有效公钥，否则拒绝关闭密码登录 ----------
AUTH_KEYS="${AUTH_KEYS:-/root/.ssh/authorized_keys}"
keyonly_guard() {
  [ -s "$AUTH_KEYS" ] || return 1
  grep -vE '^[[:space:]]*(#|$)' "$AUTH_KEYS" | grep -qE '(^|[[:space:]])(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9]+|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]{40,}'
}

# ---------- 把全部服务端文件渲染到目录（目标路径镜像）供部署 / 校验 / 对比 ----------
# 输出树根: $1。需要变量: DOMAIN SSH_PORT HY2_PORT HY2_PASSWORD [FALLBACK_PORT] [SSH_TRANSITION] [WITH_SUB] ...
render_all() {
  local out="$1"
  rm -rf "$out"; mkdir -p "$out"/{usr/local/etc/xray,etc/fail2ban/jail.d,etc/ssh/sshd_config.d,etc/systemd/system,etc/logrotate.d,etc/sysctl.d,usr/local/sbin,root/edge}
  render_xray_config                           > "$out/usr/local/etc/xray/config.json"
  render_nftables                              > "$out/etc/nftables.conf"
  render_fail2ban                              > "$out/etc/fail2ban/jail.d/edge.local"
  render_sshd_dropin                           > "$out/etc/ssh/sshd_config.d/10-edge-port.conf"
  render_tpl "$TPL_DIR/xray.service.tpl"       > "$out/etc/systemd/system/xray.service"
  render_tpl "$TPL_DIR/logrotate-xray-edge.tpl" > "$out/etc/logrotate.d/xray-edge"
  render_tpl "$TPL_DIR/sysctl-99-bbr.conf.tpl" > "$out/etc/sysctl.d/99-bbr.conf"
  render_tpl "$TPL_DIR/sysctl-99-edge-net.conf.tpl" > "$out/etc/sysctl.d/99-edge-net.conf"
  mkdir -p "$out/etc/modules-load.d"; render_tpl "$TPL_DIR/modules-load-edge.conf.tpl" > "$out/etc/modules-load.d/edge-conntrack.conf"
  render_tpl "$TPL_DIR/sshd-20-edge-hardening.conf.tpl" > "$out/etc/ssh/sshd_config.d/20-edge-hardening.conf"
  if [ "${KEY_ONLY:-0}" = 1 ]; then render_tpl "$TPL_DIR/sshd-05-key-only.conf.tpl" > "$out/etc/ssh/sshd_config.d/05-key-only.conf"; fi
  render_tpl "$TPL_DIR/edge-cert-check.sh.tpl"     > "$out/usr/local/sbin/edge-cert-check.sh"
  render_tpl "$TPL_DIR/edge-cert-check.service.tpl" > "$out/etc/systemd/system/edge-cert-check.service"
  render_tpl "$TPL_DIR/edge-cert-check.timer.tpl"   > "$out/etc/systemd/system/edge-cert-check.timer"
  if [ "${AUTO_UPDATES:-1}" = 1 ]; then
    mkdir -p "$out/etc/apt/apt.conf.d"
    render_tpl "$TPL_DIR/apt-20auto-upgrades.tpl"    > "$out/etc/apt/apt.conf.d/20auto-upgrades"
    render_tpl "$TPL_DIR/apt-52edge-unattended.tpl"  > "$out/etc/apt/apt.conf.d/52edge-unattended"
  fi
  if [ "${REALITY_ENABLE:-0}" = 1 ]; then
    mkdir -p "$out/etc/sing-box-reality"
    printf %s "$(render_reality_config)" > "$out/etc/sing-box-reality/config.json"   # 无结尾换行：与线上现有文件逐字节一致
    render_tpl "$TPL_DIR/sb-reality.service.tpl" > "$out/etc/systemd/system/sb-reality.service"
  fi
  render_tpl "$TPL_DIR/warp-watchdog.sh.tpl"   > "$out/usr/local/sbin/warp-watchdog.sh"
  render_tpl "$TPL_DIR/warp-watchdog.service.tpl" > "$out/etc/systemd/system/warp-watchdog.service"
  render_tpl "$TPL_DIR/warp-watchdog.timer.tpl"   > "$out/etc/systemd/system/warp-watchdog.timer"
  render_tpl "$TPL_DIR/cert-reload.sh.tpl"     > "$out/root/edge/cert-reload.sh"
  render_tpl "$TPL_DIR/renew-cert.sh.tpl"       > "$out/root/edge/renew-cert.sh"
  if [ "${WITH_SUB:-0}" = 1 ]; then
    mkdir -p "$out/usr/local/lib/edge-sub"
    render_tpl "$TPL_DIR/edge-sub.service.tpl"  > "$out/etc/systemd/system/edge-sub.service"
    cp "$TPL_DIR/edge-sub-server.py"              "$out/usr/local/lib/edge-sub/server.py"
  fi
  chmod 700 "$out/root/edge/"*.sh "$out/usr/local/sbin/warp-watchdog.sh" "$out/usr/local/sbin/edge-cert-check.sh"
}

# ---------- 参数解析与默认值（deploy / verify / gen-clients 共用）----------
resolve_params() { # 在 load_state 之后调用
  : "${HY2_PORT:=443}"
  : "${NODE_NAME:=HY2-EDGE-WARP}"
  : "${UP_MBPS:=100}"
  : "${DOWN_MBPS:=300}"
  : "${WITH_SUB:=0}"
  : "${SSH_CLOSED:=0}"
  : "${MASQ_MODE:=proxy}"
  : "${MASQ_URL:=https://www.wikipedia.org}"
  : "${ACCESS_LOG:=off}"            # off=不记访问日志(隐私)；on=记 /var/log/xray/access.log
  : "${HOP_RANGE:=}"                # 例 25000-29999；空=不启用端口跳跃
  : "${REALITY_ENABLE:=0}"
  : "${REALITY_DEST:=addons.mozilla.org}"
  : "${REALITY_PORT:=443}"          # REALITY 入站 TCP 端口（可选 --reality-port；默认 443）
  : "${AI_IP_RULES:=0}"
  : "${GOOGLE_VIA_WARP:=0}"         # 1 = Google 全家域名(config/google-domains.txt)也走 WARP（TCP，fail-closed）+ UDP 丢弃
  : "${AUTO_UPDATES:=1}"
  : "${CERT_ALERT_DAYS:=14}"
  if [ -z "${SERVER_IP:-}" ]; then SERVER_IP=$(detect_server_ip) || die "无法自动探测公网 IP，请用 --server-ip 指定"; fi
  : "${DOMAIN:=${SERVER_IP//./-}.sslip.io}"
  : "${ACME_EMAIL:=admin@$DOMAIN}"
  is_valid_port "$HY2_PORT" || die "HY2_PORT 非法: $HY2_PORT"
  if [ -n "${FALLBACK_PORT:-}" ]; then is_valid_port "$FALLBACK_PORT" || die "FALLBACK_PORT 非法"; [ "$FALLBACK_PORT" != "$HY2_PORT" ] || die "FALLBACK_PORT 不能等于 HY2_PORT"; fi
  case "$MASQ_MODE" in proxy|string|none) ;; *) die "MASQ_MODE 非法: $MASQ_MODE";; esac
  case "$ACCESS_LOG" in on|off) ;; *) die "ACCESS_LOG 只能 on|off";; esac
  if [ -n "$HOP_RANGE" ]; then
    [[ "$HOP_RANGE" =~ ^[0-9]+-[0-9]+$ ]] || die "HOP_RANGE 格式应为 起-止，如 25000-29999"
    local hlo=${HOP_RANGE%-*} hhi=${HOP_RANGE#*-}
    is_valid_port "$hlo" && is_valid_port "$hhi" && [ "$hlo" -lt "$hhi" ] || die "HOP_RANGE 非法: $HOP_RANGE"
    [ $((hhi-hlo)) -le 20000 ] || die "HOP_RANGE 过宽(>20000)"
    local pp
    for pp in "$HY2_PORT" "${FALLBACK_PORT:-}" "${SSH_PORT:-}" "$WARP_SOCKS_PORT"; do
      [ -n "$pp" ] && [ "$pp" -ge "$hlo" ] && [ "$pp" -le "$hhi" ] && die "HOP_RANGE $HOP_RANGE 覆盖了已用端口 $pp"
    done
    # 不得与内核临时端口范围重叠，否则本机出站连接会被劫持
    if [ -r /proc/sys/net/ipv4/ip_local_port_range ] && [ "${EDGE_DRY:-0}" != 1 ]; then
      read -r elo ehi < /proc/sys/net/ipv4/ip_local_port_range
      [ "$hlo" -le "$ehi" ] && [ "$hhi" -ge "$elo" ] && die "HOP_RANGE $HOP_RANGE 与临时端口范围 $elo-$ehi 重叠"
    fi
  fi
  local xp
  for xp in $(echo "${EXTRA_TCP_PORTS:-},${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do
    is_valid_port "$xp" || die "EXTRA_TCP_PORTS/EXTRA_UDP_PORTS 含非法端口: $xp（格式: 逗号分隔的端口号，如 9527,8080）"
  done
  for xp in $(echo "${EXTRA_TCP_PORTS:-}" | tr ',' ' '); do
    [ "$xp" != "${SSH_PORT:-}" ] || die "EXTRA_TCP_PORTS 不能包含 SSH 端口 $xp"
  done
  if [ -n "$HOP_RANGE" ]; then
    for xp in $(echo "${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do
      [ "$xp" -ge "${HOP_RANGE%-*}" ] && [ "$xp" -le "${HOP_RANGE#*-}" ] && die "EXTRA_UDP_PORTS 的 $xp 落在端口跳跃段 $HOP_RANGE 内（会被重定向到 $HY2_PORT）"
    done
  fi
  case "$REALITY_ENABLE" in 0|1) ;; *) die "REALITY_ENABLE 0|1";; esac
  case "$GOOGLE_VIA_WARP" in 0|1) ;; *) die "GOOGLE_VIA_WARP 只能 0|1";; esac
  is_valid_port "$REALITY_PORT" || die "REALITY_PORT 非法: $REALITY_PORT"
  if [ "$REALITY_ENABLE" = 1 ]; then
    [ "$REALITY_PORT" != 22 ] && [ "$REALITY_PORT" != "${SSH_PORT:-}" ] || die "REALITY_PORT 不能是 22 或 SSH 端口"
    [ "$REALITY_PORT" != "${WARP_SOCKS_PORT:-40000}" ] || die "REALITY_PORT 不能等于 WARP 本地 SOCKS 端口"
    for xp in $(echo "${EXTRA_TCP_PORTS:-}" | tr ',' ' '); do [ "$xp" != "$REALITY_PORT" ] || die "REALITY_PORT 与 EXTRA_TCP_PORTS 的 $xp 重复"; done
    if [ "$WITH_SUB" = 1 ] && [ "$REALITY_PORT" = 443 ]; then die "REALITY(TCP 443) 与订阅端点 edge-sub(TCP 443) 冲突：二者只能选一个，或用 --reality-port 把 REALITY 换到别的端口"; fi
  fi
  [[ "$REALITY_DEST" =~ ^[A-Za-z0-9.-]+$ ]] || die "REALITY_DEST 必须是域名(不含端口)"
  [[ "$CERT_ALERT_DAYS" =~ ^[0-9]+$ ]] || die "CERT_ALERT_DAYS 非法"
  if [ -n "${STATIC_SOCKS_HOST:-}" ]; then is_valid_port "${STATIC_SOCKS_PORT:-x}" || die "STATIC_SOCKS_PORT 缺失/非法"; fi
}
