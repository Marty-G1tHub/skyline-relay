#!/usr/bin/env bash
# skyline-relay 公共库：日志、状态、模板渲染、校验。被 deploy-skyline.sh / gen-clients.sh / verify-skyline.sh / tools/* source。
# shellcheck shell=bash disable=SC2034
[ -n "${SKYLINE_COMMON_LOADED:-}" ] && return 0
SKYLINE_COMMON_LOADED=1

KIT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
TPL_DIR="$KIT_DIR/templates"
SKYLINE_DIR="${SKYLINE_DIR:-/root/skyline}"
STATE_FILE="$SKYLINE_DIR/state.env"       # 非秘密参数（端口/域名/IP）
SECRETS_FILE="$SKYLINE_DIR/secrets"       # 秘密（600）：HY2_PASSWORD / SUB_TOKEN / STATIC_SOCKS_PASS

# shellcheck source=/dev/null
. "$KIT_DIR/config/versions.env"

# ---------- 日志 ----------
_c() { [ -t 2 ] && printf '\033[%sm' "$1" || true; }
log()  { printf '%s[skyline]%s %s\n' "$(_c 36)" "$(_c 0)" "$*" >&2; }
step() { printf '\n%s==> %s%s\n' "$(_c 1)" "$*" "$(_c 0)" >&2; }
warn() { printf '%s[warn]%s %s\n' "$(_c 33)" "$(_c 0)" "$*" >&2; }
die()  { printf '%s[FATAL]%s %s\n' "$(_c 31)" "$(_c 0)" "$*" >&2; exit 1; }

# ---------- 参数优先级: 命令行 > 环境变量 > state/secrets > 默认 ----------
STATE_VARS="SKYLINE_SCHEMA SERVER_IP DOMAIN SSH_PORT HY2_PORT FALLBACK_PORT SSH_CLOSED ACME_EMAIL WITH_SUB STATIC_SOCKS_HOST STATIC_SOCKS_PORT STATIC_SOCKS_USER NODE_NAME PROVIDER_NAME UP_MBPS DOWN_MBPS MASQ_MODE MASQ_URL ACCESS_LOG HOP_RANGE REALITY_ENABLE REALITY_DEST REALITY_PUBLIC_KEY AI_IP_RULES AUTO_UPDATES CERT_ALERT_DAYS KEY_ONLY EXTRA_TCP_PORTS EXTRA_UDP_PORTS REALITY_PORT STREAM_TUNE RITHMIC_PIN TCP_TUNE FQ_FLOW_LIMIT RPS_TUNE HOP_INTERVAL REALITY_DEST_BACKUP SALAMANDER_PORT SALAMANDER_ENABLE ROUTE_MONITOR MONITOR_TARGETS MONITOR_CALENDAR MONITOR_KEEP_DAYS SPEEDTEST_PORT SPEEDTEST_SERVICE CLIENT_AUTO_GROUP CLIENT_HEALTH_URL REALITY_PQ_TEST CLASH_LAYOUT CLASH_REALITY_NAME REALITY_CLIENT_PQ CLIENT_HEALTH_INTERVAL CLIENT_HEALTH_TIMEOUT CERT_RENEW_AT MONITOR_GEOIP MONITOR_RANDOM_DELAY SWAP_MB JOURNAL_MAX LEAN_SERVICES WS_BACKUP_MODE WS_HOSTNAME WS_PORT GEMINI_EXIT GOOGLE_EXIT TRANSLATE_EXIT QUIC_REJECT IPV4_ONLY_DIRECT"
SECRET_VARS="HY2_PASSWORD SUB_TOKEN STATIC_SOCKS_PASS REALITY_UUID REALITY_PRIVATE_KEY REALITY_SHORT_ID SALAMANDER_PASSWORD WS_UUID WS_PATH CLEAN_LANDING"

load_state() {
  local v saved=""
  for v in $STATE_VARS $SECRET_VARS; do
    if [ -n "${!v+x}" ]; then saved+="$v "; eval "_keep_$v=\${$v}"; fi
  done
  # shellcheck source=/dev/null
  [ -r "$STATE_FILE" ] && . "$STATE_FILE"
  # 兼容旧版 state.env：旧 STREAM_TUNE=1 曾同时包含 Rithmic/ATAS 钉死与 TCP sysctl；拆分后旧机器保持原行为（逐字节不变）
  if [ -r "$STATE_FILE" ] && grep -q '^STREAM_TUNE=1$' "$STATE_FILE"; then
    grep -q '^RITHMIC_PIN=' "$STATE_FILE" || RITHMIC_PIN=1
    grep -q '^TCP_TUNE=' "$STATE_FILE" || TCP_TUNE=1
  fi
  # 旧版把 CLEAN_LANDING 写在 state.env。secrets 未定义或为空时保留该非空值，下次 save_state 会只写入 secrets。
  local _cl_legacy="${CLEAN_LANDING:-}"
  # shellcheck source=/dev/null
  [ -r "$SECRETS_FILE" ] && . "$SECRETS_FILE"
  if [ -z "${CLEAN_LANDING:-}" ] && [ -n "$_cl_legacy" ]; then CLEAN_LANDING="$_cl_legacy"; fi
  for v in $saved; do eval "$v=\${_keep_$v}"; done
  return 0
}

_write_kv() { # file mode var...
  local f="$1" mode="$2"; shift 2
  local tmp; tmp=$(mktemp "$f.XXXXXX")
  { echo "# 由skyline-relay管理，禁止提交真实状态"; for v in "$@"; do printf '%s=%q\n' "$v" "${!v-}"; done; } > "$tmp"
  chmod "$mode" "$tmp"; mv -f "$tmp" "$f"
}
save_state() {
  SKYLINE_SCHEMA=2
  mkdir -p "$SKYLINE_DIR"; chmod 700 "$SKYLINE_DIR"
  # shellcheck disable=SC2086
  _write_kv "$STATE_FILE" 600 $STATE_VARS
  # shellcheck disable=SC2086
  _write_kv "$SECRETS_FILE" 600 $SECRET_VARS
}

# v2采用独立命名空间；不猜测或原地接管早期版本。只读渲染可读取旧字段。
require_managed_install() {
  [ -r "$STATE_FILE" ] && grep -qx 'SKYLINE_SCHEMA=2' "$STATE_FILE" \
    || die "此操作只支持已验收的v2安装；旧安装保持运行，请先按迁移说明离线审查，不会自动接管"
}
install_target_guard() {
  if [ -e "$STATE_FILE" ]; then
    require_managed_install
    return 0
  fi
  local root="${1:-}" f
  for f in "$root/usr/local/etc/sing-box/config.json" "$root/etc/systemd/system/skyline-box.service" \
           "$root/usr/local/etc/xray/config.json" "$root/etc/sing-box-reality/config.json" "$root/usr/local/etc/xray/reality.json"; do
    [ ! -e "$f" ] || die "检测到已有代理配置：拒绝在未迁移的主机执行全量新装"
  done
  # 这里只检查状态文件存在，不读取未知目录内的秘密，也不修改/删除它们。
  for f in "$root"/root/*/state.env; do
    [ ! -e "$f" ] || die "检测到既有安装状态：请先离线迁移评审；新安装器不会覆盖或停服务"
  done
}

# ---------- 小工具 ----------
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"; }
is_valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
# 拒绝会破坏 JSON / YAML / hy2 URI 权威段的字符，以及空白和控制字符。放行十六进制、字母数字与 - _
is_safe_secret() {
  local s="$1" c
  [ -n "$s" ] || return 1
  [[ "$s" == *[![:graph:]]* ]] && return 1
  for c in '"' "'" '\' '@' '#' '?' '&' '/' ':'; do
    [[ "$s" == *"$c"* ]] && return 1
  done
  return 0
}
# noble 使用 WARP_DEB_SHA256_AMD64；其它代号使用 WARP_DEB_SHA256_AMD64_<大写代号>。未钉死时输出空行。
warp_pinned_deb_sha256() {
  local cn="${1:-${OS_CODENAME:-}}" up var
  [ -n "$cn" ] || return 0
  if [ "$cn" = noble ]; then
    printf '%s\n' "${WARP_DEB_SHA256_AMD64:-}"
    return 0
  fi
  up="${cn^^}"
  var="WARP_DEB_SHA256_AMD64_${up}"
  printf '%s\n' "${!var:-}"
}

# 从一份 sing-box JSON 反推 TCP 出口。$2 必须是规则 domain_suffix / domain 数组里的精确元素。
infer_tcp_outbound() { # $1=config.json $2=domain
  jq -r --arg d "$2" '
    [ .route.rules[]?
      | select(((.domain_suffix // []) | index($d)) or ((.domain // []) | index($d)))
      | select(.outbound == "warp-v6" or .outbound == "warp" or .outbound == "landing" or .outbound == "direct")
      | select(.network == null or .network == "tcp")
      | .outbound
    ] | if length == 0 then "direct" else .[0] end
  ' "$1"
}

infer_quic_reject() { # $1=config.json → global|google|off
  jq -r '
    if any(.route.rules[]?; .network == "udp" and .port == 443 and .action == "reject"
           and ((.domain_suffix // []) | length == 0) and ((.domain // []) | length == 0))
    then "global"
    elif any(.route.rules[]?; .network == "udp" and .port == 443 and .action == "reject"
             and (((( .domain_suffix // []) | length) > 0) or (((.domain // []) | length) > 0)))
    then "google"
    else "off"
    end
  ' "$1"
}

infer_ipv4_only_direct() { # $1=config.json → on|off
  jq -r '
    if any(.route.rules[]?; .ip_version == 6 and .action == "reject"
           and ((.domain_suffix // []) | length == 0) and ((.domain // []) | length == 0)
           and ((.ip_cidr // []) | length == 0))
       or any(.outbounds[]?; .tag == "direct" and .domain_resolver.strategy == "ipv4_only")
    then "on" else "off" end
  ' "$1"
}

# 从 state.json 和/或主配置 ws-backup 入站反推。四行：mode port uuid path。都没有时 mode=off。
infer_ws_snapshot() {
  local cfg="${1:-}" st="${2:-}" mode="" port="" uuid="" path=""
  if [ -n "$st" ] && [ -r "$st" ]; then
    mode=$(jq -r '.mode // empty' "$st")
    port=$(jq -r '.port // empty' "$st")
    uuid=$(jq -r '.uuid // empty' "$st")
    path=$(jq -r '.path // empty' "$st")
  fi
  if [ -n "$cfg" ] && [ -r "$cfg" ] && jq -e '[.inbounds[]?|select(.tag=="ws-backup")]|length>=1' "$cfg" >/dev/null 2>&1; then
    [ -n "$port" ] || port=$(jq -r '.inbounds[]|select(.tag=="ws-backup")|.listen_port // empty' "$cfg")
    [ -n "$uuid" ] || uuid=$(jq -r '.inbounds[]|select(.tag=="ws-backup")|.users[0].uuid // empty' "$cfg")
    [ -n "$path" ] || path=$(jq -r '.inbounds[]|select(.tag=="ws-backup")|.transport.path // empty' "$cfg")
    [ -n "$mode" ] || mode=quick
  fi
  [ -n "$mode" ] || mode=off
  printf '%s\n' "$mode" "$port" "$uuid" "$path"
}

# 有 landing 出站时还原 socks5 URL（用户名口令按字面拼回）；没有则空行。
infer_clean_landing() {
  [ -r "${1:-}" ] || return 0
  jq -r '
    first(.outbounds[]? | select(.tag=="landing") | . as $o |
      "socks5://"
      + (if ($o.username // "") != "" then ($o.username + ":" + ($o.password // "") + "@") else "" end)
      + $o.server + ":" + ($o.server_port|tostring)
    ) // empty
  ' "$1"
}

# 把 diff / 日志里的凭据换成占位符。按字面量替换，避免值中的 / 或正则字符破坏 sed。
mask_text() {
  HY2_PASSWORD="${HY2_PASSWORD:-}" \
  SALAMANDER_PASSWORD="${SALAMANDER_PASSWORD:-}" \
  WS_UUID="${WS_UUID:-}" \
  WS_PATH="${WS_PATH:-}" \
  REALITY_PRIVATE_KEY="${REALITY_PRIVATE_KEY:-}" \
  REALITY_UUID="${REALITY_UUID:-}" \
  REALITY_SHORT_ID="${REALITY_SHORT_ID:-}" \
  CLEAN_LANDING="${CLEAN_LANDING:-}" \
  python3 -c '
import os, sys, re
data = sys.stdin.read()
def lit(val, token):
    global data
    if val:
        data = data.replace(val, token)
lit(os.environ.get("HY2_PASSWORD", ""), "<HY2_PASSWORD>")
lit(os.environ.get("SALAMANDER_PASSWORD", ""), "<SALAMANDER_PASSWORD>")
lit(os.environ.get("WS_UUID", ""), "<WS_UUID>")
lit(os.environ.get("WS_PATH", ""), "<WS_PATH>")
lit(os.environ.get("CLEAN_LANDING", ""), "<CLEAN_LANDING>")
for key in ("REALITY_PRIVATE_KEY", "REALITY_UUID", "REALITY_SHORT_ID"):
    lit(os.environ.get(key, ""), "<masked>")
data = re.sub(r"socks5://[^@\s]+@", "socks5://<masked>@", data)
data = re.sub(r"\"pass\": \"[^\"]*\"", "\"pass\": \"<masked>\"", data)
data = re.sub(r"\"(private_key|uuid|short_id|public_key|password)\": \"[^\"]*\"", "\"\\1\": \"<masked>\"", data)
data = re.sub(r"^([ \t]*[-+ ]?[ \t]*)\"[0-9a-f]{16}\",?$", "\\1\"<masked>\"", data, flags=re.M)
sys.stdout.write(data)
'
}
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
TPL_VARS="WS_PORT HY2_PASSWORD HY2_PORT CERT_DIR DOMAIN SSH_PORT SSH_PORTS_CSV SSH_LEGACY_LINE NFT_SSH_RULES NFT_FALLBACK_RULE NFT_EXTRA_RULES SERVER_IP NODE_NAME CLASH_UP CLASH_DOWN SB_UP SB_DOWN SNI_DIRECT_RULE HY2_AUTHORITY SUB_TOKEN SUB_ROOT NFT_HOP_BLOCK CERT_ALERT_DAYS REALITY_DEST CLASH_EXTRA_PROXIES CLASH_EXTRA_NAMES CLASH_RITHMIC_RULES FQ_FLOW_LIMIT CLASH_OBFS CLASH_OBFS_PW CLASH_HEADER_NOTE MONITOR_TARGETS_SP MONITOR_CALENDAR MONITOR_KEEP_DAYS SALAMANDER_PORT CLASH_AUTO_NAME_LINE CLASH_AUTO_GROUP CLASH_LOOP_RULES CLASH_RITHMIC_GROUP CLASH_FAKEIP_EXTRA MONITOR_NT_GEO MONITOR_RANDOM_DELAY_LINE JOURNAL_MAX WARP_SOCKS_PORT WARP_CHECK_V6"
render_tpl() { # template-file ; reads variables from environment
  local f="$1" c v val _had_psr=0
  if shopt -q patsub_replacement 2>/dev/null; then _had_psr=1; shopt -u patsub_replacement; fi
  [ -r "$f" ] || { [ "$_had_psr" = 1 ] && shopt -s patsub_replacement; die "模板不存在: $f"; }
  c=$(cat "$f"; printf x); c=${c%x}
  for v in $TPL_VARS; do
    [[ "$c" == *"@@$v@@"* ]] || continue
    val="${!v-}"
    if [ -z "$val" ]; then c=${c//@@$v@@/__SKYLINE_DELETE_LINE__}; else c=${c//@@$v@@/$val}; fi
  done
  [ "$_had_psr" = 1 ] && shopt -s patsub_replacement
  c=$(printf '%s' "$c" | grep -v '^[[:space:]]*__SKYLINE_DELETE_LINE__[[:space:]]*$' || true)
  if printf '%s' "$c" | grep -q '@@[A-Z_0-9]*@@' && [ "${RENDER_KEEP_PLACEHOLDERS:-0}" != 1 ]; then
    die "模板 $f 渲染后仍有未替换占位符: $(printf '%s' "$c" | grep -o '@@[A-Z_0-9]*@@' | sort -u | tr '\n' ' ')"
  fi
  printf '%s\n' "$c"
}

domains_list() { # file -> one domain per line (comments/blank stripped)
  grep -vE '^\s*(#|$)' "$1" | sed 's/[[:space:]]*#.*$//; s/[[:space:]]//g'
}
domains_json_plain() { domains_list "$1" | jq -R . | jq -s .; }   # 纯域名数组

# Google / AI 出口由 GEMINI_EXIT、GOOGLE_EXIT、TRANSLATE_EXIT 控制（见 render_singbox_config）。
# 旧变量 GOOGLE_VIA_WARP=1 仅作兼容入口，resolve_params 会映射为 warp-v6 方案 B 并给出提示。
google_domains_json() { # $1 保留参数以兼容旧调用；始终输出 google-domains.txt 的纯域名数组
  domains_json_plain "$KIT_DIR/config/google-domains.txt"
}

# 三个互相独立、默认全部关闭的可选项：
#   STREAM_TUNE=1（--stream-tune）通用长连接保活：sing-box 入站 TCP keepalive 60s/15s，direct 出站 30s/15s。需要重启 skyline-box。
#   TCP_TUNE=1   （--tcp-tune）通用 TCP sysctl（/etc/sysctl.d/99-skyline-tcp.conf）。
#   RITHMIC_PIN=1（--rithmic-pin）仅影响客户端：gen-clients.sh 另出电脑优化版 openclash-rithmic.yaml。
#                 服务端始终把 config/direct-pin-domains.txt + direct-pin-cidrs.txt 钉死 direct。
#   已部署机器单独开关：tools/apply-stream-tune.sh（--check / --apply / --disable，见脚本头部）。
direct_pin_domains_json() { # $1 忽略；始终输出直出钉死域名（供客户端等复用）
  domains_json_plain "$KIT_DIR/config/direct-pin-domains.txt"
}
direct_pin_cidrs_json() { domains_list "$KIT_DIR/config/direct-pin-cidrs.txt" | jq -R . | jq -s .; }

# 是否存在公网 IPv6（全局单播 2000::/3，且能取得默认路由源地址）
has_public_ipv6() {
  local src
  src=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}') || return 1
  [ -n "$src" ] || return 1
  case "$src" in
    fe80:*|::1|fd*|fc*) return 1;;
  esac
  # 2000::/3 以 2 或 3 开头
  case "$src" in 2*|3*) return 0;; *) return 1;; esac
}

resolve_ipv4_only_effective() {
  case "${IPV4_ONLY_DIRECT:-auto}" in
    on) IPV4_ONLY_EFFECTIVE=on;;
    off) IPV4_ONLY_EFFECTIVE=off;;
    auto)
      if has_public_ipv6; then IPV4_ONLY_EFFECTIVE=off; else IPV4_ONLY_EFFECTIVE=on; fi
      ;;
    *) die "IPV4_ONLY_DIRECT 只能是 auto|on|off";;
  esac
  export IPV4_ONLY_EFFECTIVE
}

# ---------- sing-box 1.14.4 单进程配置渲染 ----------
# 主配置：HY2 主力 + 可选备用端口/Salamander + 可选回环 VLESS+WS + 可选 REALITY，共用同一套路由底座。
masq_json() {
  case "${MASQ_MODE:-proxy}" in
    proxy)  jq -n --arg u "${MASQ_URL:-https://www.wikipedia.org}" '{type:"proxy",url:$u,rewrite_host:true}';;
    string) jq -n '{type:"string",content:"<html><head><title>404 Not Found</title></head><body><center><h1>404 Not Found</h1></center><hr><center>nginx</center></body></html>",headers:{"Content-Type":"text/html"},status_code:404}';;
    none)   echo null;;
    *) die "MASQ_MODE 非法: ${MASQ_MODE}（proxy|string|none）";;
  esac
}
ai_ips_json() {
  local f="${AI_IPS_FILE:-$SKYLINE_DIR/ai-ips.txt}"
  if [ "${AI_IP_RULES:-0}" = 1 ]; then
    [ -s "$f" ] || die "AI_IP_RULES=1 但 $f 不存在/为空；先运行 tools/gen-ai-ips.sh"
    domains_list "$f" | jq -R . | jq -s .
  else echo '[]'; fi
}

render_singbox_config() { # -> stdout
  need_cmd python3
  : "${HY2_PASSWORD:?}" "${HY2_PORT:?}" "${DOMAIN:?}"
  resolve_ipv4_only_effective
  local cert_dir="${CERT_DIR:-/etc/xray/certs/$DOMAIN}"
  # 在子 shell 导出，避免污染调用方环境（否则 load_state 会把已导出的值压过 state.env）
  (
    export KIT_DIR SKYLINE_DIR CERT_DIR="$cert_dir" \
      HY2_PASSWORD HY2_PORT DOMAIN FALLBACK_PORT SALAMANDER_PORT SALAMANDER_ENABLE SALAMANDER_PASSWORD \
      MASQ_MODE MASQ_URL ACCESS_LOG STREAM_TUNE UP_MBPS DOWN_MBPS \
      WARP_SOCKS_PORT \
      REALITY_ENABLE REALITY_UUID REALITY_PRIVATE_KEY REALITY_SHORT_ID REALITY_DEST REALITY_PORT \
      WS_BACKUP_MODE WS_UUID WS_PATH WS_PORT \
      GEMINI_EXIT GOOGLE_EXIT TRANSLATE_EXIT QUIC_REJECT IPV4_ONLY_DIRECT IPV4_ONLY_EFFECTIVE CLEAN_LANDING \
      STATIC_SOCKS_HOST STATIC_SOCKS_PORT STATIC_SOCKS_USER STATIC_SOCKS_PASS \
      AI_IP_RULES AI_IPS_FILE SINGBOX_INBOUNDS
    python3 "$KIT_DIR/lib/render_singbox.py"
  )
}

# 独立 WS 备用（不改主进程时）只渲染回环 VLESS+WS 入站，路由/出站与主配置一致。
render_ws_singbox_config() {
  SINGBOX_INBOUNDS=ws render_singbox_config
}

reality_pubkey_from_privkey() { # $1 = base64url(无填充) X25519 私钥 -> stdout 43 字符公钥
  local priv="$1" b64 pad pub
  need_cmd openssl
  b64=$(printf '%s' "$priv" | tr -- '-_' '+/')
  case $(( ${#b64} % 4 )) in
    2) pad="==";;
    3) pad="=";;
    0) pad="";;
    *) return 1;;
  esac
  pub=$( { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'; printf '%s%s' "$b64" "$pad" | base64 -d; } \
    | openssl pkey -inform DER -pubout -outform DER 2>/dev/null \
    | tail -c 32 | base64 -w0 | tr '+/' '-_' | tr -d '=' )
  [ ${#pub} -eq 43 ] || return 1
  printf '%s\n' "$pub"
}

reality_keygen() { # 生成 REALITY_UUID / REALITY_PRIVATE_KEY / REALITY_PUBLIC_KEY / REALITY_SHORT_ID（仅当缺失；用 openssl，不依赖已安装 xray）
  local tmp
  [ -n "${REALITY_UUID:-}" ] || REALITY_UUID=$(cat /proc/sys/kernel/random/uuid)
  [ -n "${REALITY_SHORT_ID:-}" ] || REALITY_SHORT_ID=$(rand_hex 8)
  if [ -z "${REALITY_PRIVATE_KEY:-}" ]; then
    need_cmd openssl; tmp=$(mktemp)
    openssl genpkey -algorithm X25519 -out "$tmp" 2>/dev/null || { rm -f "$tmp"; die "openssl 生成 X25519 密钥失败"; }
    REALITY_PRIVATE_KEY=$(openssl pkey -in "$tmp" -outform DER | tail -c 32 | base64 -w0 | tr '+/' '-_' | tr -d '=')
    rm -f "$tmp"
  fi
  if [ -z "${REALITY_PUBLIC_KEY:-}" ]; then
    REALITY_PUBLIC_KEY=$(reality_pubkey_from_privkey "$REALITY_PRIVATE_KEY") || die "openssl 推导 REALITY 公钥失败"
  fi
  [ ${#REALITY_PRIVATE_KEY} -eq 43 ] && [ ${#REALITY_PUBLIC_KEY} -eq 43 ] || die "REALITY 密钥长度异常"
}

# ---------- nftables / fail2ban / sshd 渲染 ----------
# SSH_TRANSITION=1 时额外放行/监听 22（防止切端口时把自己锁在外面）
ssh_ports_csv() { if [ "${SSH_TRANSITION:-0}" = 1 ]; then echo "22,$SSH_PORT"; else echo "$SSH_PORT"; fi; }

render_nftables() {
  local rules fb=""
  rules="    tcp dport $SSH_PORT ct state new accept comment \"ssh\""
  if [ "${SSH_TRANSITION:-0}" = 1 ]; then
    rules+=$'\n'"    tcp dport 22 ct state new accept comment \"ssh-legacy-22 (TRANSITION; removed by deploy-skyline.sh --close-ssh22)\""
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
  # HY2+Salamander 冷备：只有 SALAMANDER_ENABLE=1 才放行（默认关闭 = 端口不开）
  if [ -n "${SALAMANDER_PORT:-}" ] && [ "${SALAMANDER_ENABLE:-0}" = 1 ]; then
    extra+="${extra:+$'\n'}    udp dport $SALAMANDER_PORT accept comment \"hy2 salamander standby (SALAMANDER_ENABLE)\""
  fi
  local hop=""
  if [ -n "${HOP_RANGE:-}" ]; then
    local lo=${HOP_RANGE%-*} hi=${HOP_RANGE#*-}
    hop=$'table inet skyline_nat {\n  chain prerouting {\n    type nat hook prerouting priority dstnat; policy accept;\n'
    hop+="    udp dport $lo-$hi counter redirect to :$HY2_PORT comment \"hysteria2 port hopping -> $HY2_PORT\""$'\n  }\n}'
    # 跳跃段内的包被 NAT 改成 HY2_PORT 后，由 input 链的 "udp dport HY2_PORT accept" 放行（dstnat 先于 input）
  fi
  NFT_SSH_RULES="$rules" NFT_FALLBACK_RULE="$fb" NFT_EXTRA_RULES="$extra" NFT_HOP_BLOCK="$hop" render_tpl "$TPL_DIR/nftables.conf.tpl"
}
render_fail2ban() { SSH_PORTS_CSV="$(ssh_ports_csv)" render_tpl "$TPL_DIR/fail2ban-skyline.local.tpl"; }
render_sshd_dropin() {
  local legacy=""; [ "${SSH_TRANSITION:-0}" = 1 ] && legacy="Port 22"
  SSH_LEGACY_LINE="$legacy" render_tpl "$TPL_DIR/sshd-10-skyline-port.conf.tpl"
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
  rm -rf "$out"; mkdir -p "$out"/{usr/local/etc/sing-box,etc/fail2ban/jail.d,etc/ssh/sshd_config.d,etc/systemd/system,etc/logrotate.d,etc/sysctl.d,usr/local/sbin,root/skyline,var/log/skyline}
  render_singbox_config                        > "$out/usr/local/etc/sing-box/config.json"
  render_nftables                              > "$out/etc/nftables.conf"
  render_fail2ban                              > "$out/etc/fail2ban/jail.d/skyline.local"
  render_sshd_dropin                           > "$out/etc/ssh/sshd_config.d/10-skyline-port.conf"
  render_tpl "$TPL_DIR/skyline-box.service.tpl" > "$out/etc/systemd/system/skyline-box.service"
  render_tpl "$TPL_DIR/logrotate-skyline-box.tpl" > "$out/etc/logrotate.d/skyline-box"
  render_tpl "$TPL_DIR/logrotate-skyline-acme.tpl" > "$out/etc/logrotate.d/skyline-acme"
  render_tpl "$TPL_DIR/sysctl-99-bbr.conf.tpl" > "$out/etc/sysctl.d/99-bbr.conf"
  render_tpl "$TPL_DIR/sysctl-99-skyline-net.conf.tpl" > "$out/etc/sysctl.d/99-skyline-net.conf"
  if [ "${TCP_TUNE:-0}" = 1 ]; then render_tpl "$TPL_DIR/sysctl-99-skyline-tcp.conf.tpl" > "$out/etc/sysctl.d/99-skyline-tcp.conf"; fi
  if [ "${FQ_FLOW_LIMIT:-0}" != 0 ]; then
    render_tpl "$TPL_DIR/skyline-fq-tune.sh.tpl"      > "$out/usr/local/sbin/skyline-fq-tune.sh"
    render_tpl "$TPL_DIR/skyline-fq-tune.service.tpl" > "$out/etc/systemd/system/skyline-fq-tune.service"
    chmod 700 "$out/usr/local/sbin/skyline-fq-tune.sh"
  fi
  if [ "${RPS_TUNE:-0}" = 1 ]; then
    render_tpl "$TPL_DIR/sysctl-99-skyline-rps.conf.tpl" > "$out/etc/sysctl.d/99-skyline-rps.conf"
    render_tpl "$TPL_DIR/skyline-rps.sh.tpl"             > "$out/usr/local/sbin/skyline-rps.sh"
    render_tpl "$TPL_DIR/skyline-rps.service.tpl"        > "$out/etc/systemd/system/skyline-rps.service"
    chmod 700 "$out/usr/local/sbin/skyline-rps.sh"
  fi
  # Salamander 冷备作为主进程的额外 HY2 入站：仅当 SALAMANDER_PORT 非空且 SALAMANDER_ENABLE=1 时才写入 config.json 并由 nft 放行。
  if [ "${ROUTE_MONITOR:-0}" = 1 ]; then
    render_route_monitor "$out/usr/local/sbin/skyline-route-monitor.sh" "$out/etc/systemd/system"
    chmod 700 "$out/usr/local/sbin/skyline-route-monitor.sh"
  fi
  if [ "${SWAP_MB:-0}" != 0 ]; then render_tpl "$TPL_DIR/sysctl-99-skyline-swap.conf.tpl" > "$out/etc/sysctl.d/99-skyline-swap.conf"; fi
  if [ -n "${JOURNAL_MAX:-}" ]; then mkdir -p "$out/etc/systemd/journald.conf.d"; render_tpl "$TPL_DIR/journald-skyline.conf.tpl" > "$out/etc/systemd/journald.conf.d/50-skyline.conf"; fi
  mkdir -p "$out/etc/modules-load.d"; render_tpl "$TPL_DIR/modules-load-skyline.conf.tpl" > "$out/etc/modules-load.d/skyline-conntrack.conf"
  render_tpl "$TPL_DIR/sshd-20-skyline-hardening.conf.tpl" > "$out/etc/ssh/sshd_config.d/20-skyline-hardening.conf"
  if [ "${KEY_ONLY:-0}" = 1 ]; then render_tpl "$TPL_DIR/sshd-05-key-only.conf.tpl" > "$out/etc/ssh/sshd_config.d/05-key-only.conf"; fi
  render_tpl "$TPL_DIR/skyline-cert-check.sh.tpl"     > "$out/usr/local/sbin/skyline-cert-check.sh"
  render_tpl "$TPL_DIR/skyline-cert-check.service.tpl" > "$out/etc/systemd/system/skyline-cert-check.service"
  render_tpl "$TPL_DIR/skyline-cert-check.timer.tpl"   > "$out/etc/systemd/system/skyline-cert-check.timer"
  if [ "${AUTO_UPDATES:-1}" = 1 ]; then
    mkdir -p "$out/etc/apt/apt.conf.d"
    render_tpl "$TPL_DIR/apt-20auto-upgrades.tpl"    > "$out/etc/apt/apt.conf.d/20auto-upgrades"
    render_tpl "$TPL_DIR/apt-52skyline-unattended.tpl"  > "$out/etc/apt/apt.conf.d/52skyline-unattended"
  fi
  # REALITY 作为主进程入站写入同一份 /usr/local/etc/sing-box/config.json，不再单独生成 sb-reality。
  local warp_check_v6=0
  if [ "${GEMINI_EXIT:-direct}" = warp-v6 ] || [ "${GOOGLE_EXIT:-direct}" = warp-v6 ] || [ "${TRANSLATE_EXIT:-inherit}" = warp-v6 ]; then
    warp_check_v6=1
  fi
  WARP_CHECK_V6="$warp_check_v6" render_tpl "$TPL_DIR/warp-watchdog.sh.tpl" > "$out/usr/local/sbin/warp-watchdog.sh"
  render_tpl "$TPL_DIR/warp-watchdog.service.tpl" > "$out/etc/systemd/system/warp-watchdog.service"
  render_tpl "$TPL_DIR/warp-watchdog.timer.tpl"   > "$out/etc/systemd/system/warp-watchdog.timer"
  render_tpl "$TPL_DIR/cert-reload.sh.tpl"     > "$out/root/skyline/cert-reload.sh"
  render_tpl "$TPL_DIR/renew-cert.sh.tpl"       > "$out/root/skyline/renew-cert.sh"
  if [ "${WITH_SUB:-0}" = 1 ]; then
    mkdir -p "$out/usr/local/lib/skyline-sub"
    render_tpl "$TPL_DIR/skyline-sub.service.tpl"  > "$out/etc/systemd/system/skyline-sub.service"
    cp "$TPL_DIR/skyline-sub-server.py"              "$out/usr/local/lib/skyline-sub/server.py"
  fi
  chmod 700 "$out/root/skyline/"*.sh "$out/usr/local/sbin/warp-watchdog.sh" "$out/usr/local/sbin/skyline-cert-check.sh"
}

# ---------- 回程监测渲染（render_all 与 tools/route-monitor.sh 共用）----------
render_route_monitor() { # $1 = 脚本输出路径  $2 = unit 输出目录
  local geo="-g en"; [ "${MONITOR_GEOIP:-1}" = 0 ] && geo="-d disable-geoip"
  local rd=""; [ "${MONITOR_RANDOM_DELAY:-0}" != 0 ] && rd="RandomizedDelaySec=$MONITOR_RANDOM_DELAY"
  MONITOR_TARGETS_SP="${MONITOR_TARGETS//,/ }" MONITOR_NT_GEO="$geo" render_tpl "$TPL_DIR/skyline-route-monitor.sh.tpl" > "$1"
  render_tpl "$TPL_DIR/skyline-route-monitor.service.tpl" > "$2/skyline-route-monitor.service"
  MONITOR_RANDOM_DELAY_LINE="$rd" render_tpl "$TPL_DIR/skyline-route-monitor.timer.tpl" > "$2/skyline-route-monitor.timer"
}

# ---------- 证书续期 cron：CERT_RENEW_AT（北京时间 HH:MM）→ 服务器本地时区的 cron 行（每天一次）----------
cert_renew_cron_line() { # $1 = SKYLINE_DIR
  local hh=${CERT_RENEW_AT%:*} mm=${CERT_RENEW_AT#*:} lh lm
  # 用 date 把「今天北京时间 HH:MM」换算成服务器本地时间（服务器多为 UTC；两地都无夏令时问题时结果每天相同）
  read -r lh lm < <(date -d "TZ=\"Asia/Shanghai\" $(TZ=Asia/Shanghai date +%F) $hh:$mm" +'%-H %-M')
  echo "$lm $lh * * * $1/renew-cert.sh >> /var/log/acme-renew.log 2>&1"
}

# ---------- 参数解析与默认值（deploy / verify / gen-clients 共用）----------
resolve_params() { # 在 load_state 之后调用
  : "${HY2_PORT:=443}"
  : "${NODE_NAME:=HY2-WARP}"
  : "${UP_MBPS:=0}"                 # 0 = 客户端不写 up/down → HY2 走 BBR（推荐）；>0 = Brutal 固定速率
  : "${DOWN_MBPS:=0}"
  : "${WITH_SUB:=0}"
  : "${SSH_CLOSED:=0}"
  : "${MASQ_MODE:=proxy}"
  : "${MASQ_URL:=https://www.wikipedia.org}"
  : "${ACCESS_LOG:=off}"            # off=warn（journald）；on=info 并写入 /var/log/skyline/box.log
  : "${HOP_RANGE:=}"                # 例 25000-29999；空=不启用端口跳跃
  : "${REALITY_ENABLE:=0}"
  : "${WS_BACKUP_MODE:=off}"
  : "${WS_HOSTNAME:=}"
  : "${WS_PORT:=18080}"
  : "${GEMINI_EXIT:=direct}"
  : "${GOOGLE_EXIT:=direct}"
  : "${TRANSLATE_EXIT:=inherit}"
  : "${QUIC_REJECT:=global}"
  : "${IPV4_ONLY_DIRECT:=auto}"
  : "${CLEAN_LANDING:=}"
  case "$WS_BACKUP_MODE" in off|quick|domain) ;; *) die "WS_BACKUP_MODE: off|quick|domain";; esac
  if [ "$WS_BACKUP_MODE" = domain ]; then
    [[ "$WS_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "$WS_HOSTNAME" == *.* ]] || die "domain 模式需要合法 WS_HOSTNAME"
  fi
  : "${REALITY_DEST:=addons.mozilla.org}"
  : "${REALITY_PORT:=443}"          # REALITY 入站 TCP 端口（可选 --reality-port；默认 443）
  : "${AI_IP_RULES:=0}"
  : "${STREAM_TUNE:=0}"             # 1 = 通用长连接保活（TCP keepalive）；需重启 skyline-box
  : "${TCP_TUNE:=0}"                # 1 = 通用 TCP sysctl（99-skyline-tcp.conf）
  : "${RITHMIC_PIN:=0}"             # 1 = 客户端另出电脑优化版订阅；服务端始终钉死 Rithmic/ATAS 为 direct
  : "${AUTO_UPDATES:=1}"
  : "${CERT_ALERT_DAYS:=14}"
  : "${FQ_FLOW_LIMIT:=0}"           # >0 = 开机后把网卡 fq qdisc 的 flow_limit 调到该值（推荐 1000）；0 = 不动（内核默认 100）
  : "${RPS_TUNE:=0}"                # 1 = 多核+单/少队列网卡开启 RPS 软中断分摊 + 调高 netdev_budget（99-skyline-rps.conf + skyline-rps.service）；0 = 不动
  : "${HOP_INTERVAL:=30}"           # 端口跳跃间隔(秒)，必须是纯整数（默认 30）。旧的 "20-60" 字符串区间已废弃（会让 NetProxy 等导入失败），resolve_params 回落到 30
  : "${REALITY_DEST_BACKUP:=}"      # REALITY 备用伪装目标（只记录；tools/switch-reality-dest.sh 一键切换）
  : "${SALAMANDER_PORT:=}"          # HY2+Salamander 冷备 UDP 端口；空 = 不准备
  : "${SALAMANDER_ENABLE:=0}"       # 1 = 冷备启用（服务运行 + nft 放行）；0 = 只准备不启用
  : "${ROUTE_MONITOR:=0}"           # 1 = 每晚 nexttrace + ping 回程监测（需要 MONITOR_TARGETS）
  : "${MONITOR_TARGETS:=}"          # 逗号分隔的监测目标（稳定的运营商骨干/DNS IP；不要用家宽 IP）
  : "${MONITOR_CALENDAR:=*-*-* 21:00:00 Asia/Shanghai}"
  : "${MONITOR_KEEP_DAYS:=30}"
  : "${SPEEDTEST_PORT:=}"           # 同机测速端（如 tracewing）端口；默认关闭，tools/speedtest-port.sh --open 临时开（运行时 nft 规则 + 定时自动关）
  : "${SPEEDTEST_SERVICE:=tracewing}" # 测速端 systemd 服务名（--open 只 start 不 enable；--close disable --now）
  : "${CLIENT_AUTO_GROUP:=1}"       # 1 = OpenClash yaml 多出 url-test 自动测速组 AUTO（仅 HY2 节点，tolerance: 50），放在 PROXY 首位
  : "${CLIENT_HEALTH_URL:=http://www.gstatic.com/generate_204}"  # 定版 AUTO(url-test) 健康检查 URL
  : "${CLASH_REALITY_NAME:=}"       # REALITY 基名（yaml/json/链接共用；空 = VLESS-REALITY，禁止无故 SKYLINE）；PQ = <此名>-PQ / classic 下 -PQ-TEST
  : "${CLASH_LAYOUT:=classic}"      # OpenClash yaml 命名布局：classic（默认，<Provider>-节点名、<Provider>-AUTO 仅含 HY2）| plain（yaml 无前缀、AUTO 仅含 HY2、PQ 名 -PQ；REALITY 基名仍与 json/链接共用 CLASH_REALITY_NAME）
  : "${REALITY_PQ_TEST:=0}"         # 1 = OpenClash yaml 另加一个 REALITY 测试节点（X25519MLKEM768 混合密钥交换），原节点不变
  : "${REALITY_CLIENT_PQ:=0}"       # 1 = OpenClash yaml 主 REALITY 节点也开 X25519MLKEM768（ClientHello 与真 Chrome 一致）；json/链接不变
  : "${CLIENT_HEALTH_INTERVAL:=300}" # AUTO(url-test) 健康检查间隔(秒)
  : "${CLIENT_HEALTH_TIMEOUT:=3000}" # 保留兼容校验；定版 AUTO(url-test) 不写出 timeout，只用 interval + tolerance: 50
  : "${CERT_RENEW_AT:=04:07}"       # 证书续期 cron 时刻（北京时间 HH:MM，每天一次；续期到期时会短暂停 REALITY，放在凌晨低峰）
  : "${MONITOR_GEOIP:=1}"           # 回程监测 nexttrace 是否查 GeoIP（1 = 走 nexttrace 在线 API；0 = -d disable-geoip，不把跳点/目标发给第三方）
  : "${MONITOR_RANDOM_DELAY:=0}"    # 回程监测 timer RandomizedDelaySec（秒）；0 = 准点（推荐 1800，避免固定时刻的可识别行为）
  : "${SWAP_MB:=0}"                 # >0 = 建 /swapfile-skyline（MB）+ vm.swappiness=10 防 OOM；0 = 不动
  : "${JOURNAL_MAX:=}"              # 非空(如 50M) = journald SystemMaxUse/RuntimeMaxUse 上限；空 = 不动
  : "${LEAN_SERVICES:=0}"           # 1 = 停用 VPS 用不到的 multipathd/apport（省内存；无多路径设备时才停）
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
    if [ -r /proc/sys/net/ipv4/ip_local_port_range ] && [ "${SKYLINE_DRY:-0}" != 1 ]; then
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
  if [ -n "$SPEEDTEST_PORT" ]; then
    is_valid_port "$SPEEDTEST_PORT" || die "SPEEDTEST_PORT 非法: $SPEEDTEST_PORT"
    for xp in 22 "${SSH_PORT:-}" "$HY2_PORT" "${FALLBACK_PORT:-}" "${REALITY_PORT:-}" "${WARP_SOCKS_PORT:-40000}" "${SALAMANDER_PORT:-}" $(echo "${EXTRA_TCP_PORTS:-},${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do
      [ -n "$xp" ] && [ "$xp" = "$SPEEDTEST_PORT" ] && die "SPEEDTEST_PORT $SPEEDTEST_PORT 与已用端口/EXTRA_*_PORTS 冲突（测速端口由 tools/speedtest-port.sh 单独管理）"
    done
    if [ "${WS_BACKUP_MODE:-off}" != off ] && [ -n "${WS_PORT:-}" ] && [ "$WS_PORT" = "$SPEEDTEST_PORT" ]; then
      die "SPEEDTEST_PORT $SPEEDTEST_PORT 与 WS_PORT 冲突"
    fi
    if [ -n "${HOP_RANGE:-}" ] && [[ "$HOP_RANGE" =~ ^[0-9]+-[0-9]+$ ]] && [ "$SPEEDTEST_PORT" -ge "${HOP_RANGE%-*}" ] && [ "$SPEEDTEST_PORT" -le "${HOP_RANGE#*-}" ]; then
      die "SPEEDTEST_PORT $SPEEDTEST_PORT 落在端口跳跃段 $HOP_RANGE 内"
    fi
    [[ "$SPEEDTEST_SERVICE" =~ ^[A-Za-z0-9@._-]+$ ]] || die "SPEEDTEST_SERVICE 非法: $SPEEDTEST_SERVICE"
  fi
  case "$CLIENT_AUTO_GROUP" in 0|1) ;; *) die "CLIENT_AUTO_GROUP 只能 0|1";; esac
  case "$REALITY_PQ_TEST" in 0|1) ;; *) die "REALITY_PQ_TEST 只能 0|1";; esac
  case "$CLASH_LAYOUT" in classic|plain) ;; *) die "CLASH_LAYOUT 只能 classic|plain";; esac
  [[ -z "$CLASH_REALITY_NAME" || "$CLASH_REALITY_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "CLASH_REALITY_NAME 只允许字母数字 . _ -"
  case "$REALITY_CLIENT_PQ" in 0|1) ;; *) die "REALITY_CLIENT_PQ 只能 0|1";; esac
  [[ "$CLIENT_HEALTH_INTERVAL" =~ ^[0-9]+$ ]] && [ "$CLIENT_HEALTH_INTERVAL" -ge 30 ] && [ "$CLIENT_HEALTH_INTERVAL" -le 3600 ] || die "CLIENT_HEALTH_INTERVAL 应为 30-3600 秒"
  [[ "$CLIENT_HEALTH_TIMEOUT" =~ ^[0-9]+$ ]] && [ "$CLIENT_HEALTH_TIMEOUT" -ge 500 ] && [ "$CLIENT_HEALTH_TIMEOUT" -le 10000 ] || die "CLIENT_HEALTH_TIMEOUT 应为 500-10000 毫秒"
  [[ "$CERT_RENEW_AT" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "CERT_RENEW_AT 格式应为 HH:MM（北京时间）"
  case "$MONITOR_GEOIP" in 0|1) ;; *) die "MONITOR_GEOIP 只能 0|1";; esac
  [[ "$MONITOR_RANDOM_DELAY" =~ ^[0-9]+$ ]] && [ "$MONITOR_RANDOM_DELAY" -le 7200 ] || die "MONITOR_RANDOM_DELAY 应为 0-7200 秒"
  [[ "$SWAP_MB" =~ ^[0-9]+$ ]] && [ "$SWAP_MB" -le 8192 ] || die "SWAP_MB 应为 0-8192"
  [[ -z "$JOURNAL_MAX" || "$JOURNAL_MAX" =~ ^[0-9]+[KMG]$ ]] || die "JOURNAL_MAX 格式如 50M"
  case "$LEAN_SERVICES" in 0|1) ;; *) die "LEAN_SERVICES 只能 0|1";; esac
  [[ "$CLIENT_HEALTH_URL" =~ ^https?://[A-Za-z0-9._:/?=-]+$ ]] || die "CLIENT_HEALTH_URL 非法: $CLIENT_HEALTH_URL"
  if [ -n "$HOP_RANGE" ]; then
    for xp in $(echo "${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do
      [ "$xp" -ge "${HOP_RANGE%-*}" ] && [ "$xp" -le "${HOP_RANGE#*-}" ] && die "EXTRA_UDP_PORTS 的 $xp 落在端口跳跃段 $HOP_RANGE 内（会被重定向到 $HY2_PORT）"
    done
  fi
  case "$REALITY_ENABLE" in 0|1) ;; *) die "REALITY_ENABLE 0|1";; esac
  # 兼容旧 --google-via-warp：仅当新出口参数仍是默认值时，映射为送中机方案 B。
  case "${GOOGLE_VIA_WARP:-0}" in
    0) ;;
    1)
      if [ "${GEMINI_EXIT_SET:-0}" = 1 ] || [ "${GOOGLE_EXIT_SET:-0}" = 1 ] || [ "${TRANSLATE_EXIT_SET:-0}" = 1 ]; then
        if [ "$GEMINI_EXIT" = warp-v6 ] && [ "$GOOGLE_EXIT" = warp-v6 ] && [ "$TRANSLATE_EXIT" = inherit ]; then
          warn "已弃用 --google-via-warp：与当前 --gemini-exit/--google-exit/--translate-exit 一致，按新参数生效"
        else
          die "同时指定了旧 --google-via-warp 与不同的 --gemini-exit/--google-exit/--translate-exit；请只使用新参数"
        fi
      else
        GEMINI_EXIT=warp-v6
        GOOGLE_EXIT=warp-v6
        TRANSLATE_EXIT=inherit
        warn "已弃用 --google-via-warp / GOOGLE_VIA_WARP=1：已映射为 --gemini-exit=warp-v6 --google-exit=warp-v6 --translate-exit=inherit"
      fi
      ;;
    *) die "GOOGLE_VIA_WARP 只能 0|1（已弃用，请改用 --google-exit 等）";;
  esac
  case "$GEMINI_EXIT" in direct|warp-v6|warp|landing) ;; *) die "GEMINI_EXIT 只能是 direct|warp-v6|warp|landing";; esac
  case "$GOOGLE_EXIT" in direct|warp-v6|warp|landing) ;; *) die "GOOGLE_EXIT 只能是 direct|warp-v6|warp|landing";; esac
  case "$TRANSLATE_EXIT" in inherit|direct|warp-v6|warp|landing) ;; *) die "TRANSLATE_EXIT 只能是 inherit|direct|warp-v6|warp|landing";; esac
  case "$QUIC_REJECT" in global|google|off) ;; *) die "QUIC_REJECT 只能是 global|google|off";; esac
  case "$IPV4_ONLY_DIRECT" in auto|on|off) ;; *) die "IPV4_ONLY_DIRECT 只能是 auto|on|off";; esac
  if [ -n "${HY2_PASSWORD:-}" ]; then is_safe_secret "$HY2_PASSWORD" || die "HY2_PASSWORD 含非法字符（不允许空白、引号、反斜杠以及 @ # ? & / :）"; fi
  if [ -n "${SALAMANDER_PASSWORD:-}" ]; then is_safe_secret "$SALAMANDER_PASSWORD" || die "SALAMANDER_PASSWORD 含非法字符（不允许空白、引号、反斜杠以及 @ # ? & / :）"; fi
  local _exits="$GEMINI_EXIT $GOOGLE_EXIT $TRANSLATE_EXIT"
  if [[ " $_exits " == *" landing "* ]] && [ -z "${CLEAN_LANDING:-}" ]; then
    die "已选择 *-exit=landing，必须同时提供 --clean-landing（socks5://host:port 或 host:port），不会静默回落"
  fi
  if [ "${WS_BACKUP_MODE:-off}" != off ]; then
    is_valid_port "${WS_PORT:-x}" || die "WS_PORT 非法"
    for xp in 22 443 "${SSH_PORT:-}" "${WARP_SOCKS_PORT:-40000}" "${SPEEDTEST_PORT:-}"; do
      [ -n "$xp" ] && [ "$xp" = "$WS_PORT" ] && die "WS_PORT $WS_PORT 与已用端口 $xp 冲突"
    done
    if [ "${REALITY_ENABLE:-0}" = 1 ] && [ -n "${REALITY_PORT:-}" ] && [ "$WS_PORT" = "$REALITY_PORT" ]; then
      die "WS_PORT $WS_PORT 与 REALITY_PORT 冲突"
    fi
    for xp in $(echo "${EXTRA_TCP_PORTS:-}" | tr ',' ' '); do
      [ -n "$xp" ] && [ "$xp" = "$WS_PORT" ] && die "WS_PORT $WS_PORT 与 EXTRA_TCP_PORTS 的 $xp 冲突"
    done
    if [ -z "${WS_UUID:-}" ]; then WS_UUID=$(cat /proc/sys/kernel/random/uuid); fi
    if [ -z "${WS_PATH:-}" ]; then WS_PATH="/$(rand_hex 12)"; fi
    [[ "$WS_UUID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "WS_UUID 格式无效"
    [[ "$WS_PATH" =~ ^/[a-zA-Z0-9_-]+$ ]] || die "WS_PATH 无效"
  fi
  resolve_ipv4_only_effective
  case "$STREAM_TUNE" in 0|1) ;; *) die "STREAM_TUNE 只能 0|1";; esac
  case "$TCP_TUNE" in 0|1) ;; *) die "TCP_TUNE 只能 0|1";; esac
  case "$RITHMIC_PIN" in 0|1) ;; *) die "RITHMIC_PIN 只能 0|1";; esac
  is_valid_port "$REALITY_PORT" || die "REALITY_PORT 非法: $REALITY_PORT"
  if [ "$REALITY_ENABLE" = 1 ]; then
    [ "$REALITY_PORT" != 22 ] && [ "$REALITY_PORT" != "${SSH_PORT:-}" ] || die "REALITY_PORT 不能是 22 或 SSH 端口"
    [ "$REALITY_PORT" != "${WARP_SOCKS_PORT:-40000}" ] || die "REALITY_PORT 不能等于 WARP 本地 SOCKS 端口"
    for xp in $(echo "${EXTRA_TCP_PORTS:-}" | tr ',' ' '); do [ "$xp" != "$REALITY_PORT" ] || die "REALITY_PORT 与 EXTRA_TCP_PORTS 的 $xp 重复"; done
    if [ "$WITH_SUB" = 1 ] && [ "$REALITY_PORT" = 443 ]; then die "REALITY(TCP 443) 与订阅端点 skyline-sub(TCP 443) 冲突：二者只能选一个，或用 --reality-port 把 REALITY 换到别的端口"; fi
  fi
  [[ "$REALITY_DEST" =~ ^[A-Za-z0-9.-]+$ ]] || die "REALITY_DEST 必须是域名(不含端口)"
  [[ "$CERT_ALERT_DAYS" =~ ^[0-9]+$ ]] || die "CERT_ALERT_DAYS 非法"
  [[ "$UP_MBPS" =~ ^[0-9]+$ ]] && [[ "$DOWN_MBPS" =~ ^[0-9]+$ ]] || die "UP_MBPS/DOWN_MBPS 必须是非负整数（0 = BBR）"
  [[ "$FQ_FLOW_LIMIT" =~ ^[0-9]+$ ]] || die "FQ_FLOW_LIMIT 非法: $FQ_FLOW_LIMIT（0 = 关闭，或 100..100000）"
  if [ "$FQ_FLOW_LIMIT" != 0 ]; then [ "$FQ_FLOW_LIMIT" -ge 100 ] && [ "$FQ_FLOW_LIMIT" -le 100000 ] || die "FQ_FLOW_LIMIT 应在 100..100000（推荐 1000）"; fi
  case "$RPS_TUNE" in 0|1) ;; *) die "RPS_TUNE 只能 0|1";; esac
  if [[ "$HOP_INTERVAL" =~ ^[0-9]+$ ]]; then
    [ "$HOP_INTERVAL" -ge 5 ] && [ "$HOP_INTERVAL" -le 3600 ] || die "HOP_INTERVAL 应在 5..3600 秒"
  elif [[ "$HOP_INTERVAL" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    # 兼容旧 state.env / 旧参数：字符串区间会让 NetProxy 等客户端导入失败，合法区间回落到默认 30
    [ "${BASH_REMATCH[1]}" -ge 5 ] && [ "${BASH_REMATCH[1]}" -lt "${BASH_REMATCH[2]}" ] && [ "${BASH_REMATCH[2]}" -le 3600 ] || die "HOP_INTERVAL 区间非法: $HOP_INTERVAL（已废弃，请改用纯整数，如 30）"
    warn "HOP_INTERVAL=$HOP_INTERVAL 已废弃（Mihomo/NetProxy 不接受字符串区间），已回落到 30"
    HOP_INTERVAL=30
  else die "HOP_INTERVAL 必须是纯整数（如 30）"; fi
  if [ -n "$REALITY_DEST_BACKUP" ]; then
    [[ "$REALITY_DEST_BACKUP" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "REALITY_DEST_BACKUP 必须是域名(不含端口)"
    [ "$REALITY_DEST_BACKUP" != "$REALITY_DEST" ] || die "REALITY_DEST_BACKUP 不能与 REALITY_DEST 相同"
  fi
  case "$SALAMANDER_ENABLE" in 0|1) ;; *) die "SALAMANDER_ENABLE 只能 0|1";; esac
  if [ -n "$SALAMANDER_PORT" ]; then
    is_valid_port "$SALAMANDER_PORT" || die "SALAMANDER_PORT 非法: $SALAMANDER_PORT"
    for xp in "$HY2_PORT" "${FALLBACK_PORT:-}" "${SSH_PORT:-}" 22 "$WARP_SOCKS_PORT" $(echo "${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do
      [ -n "$xp" ] && [ "$xp" = "$SALAMANDER_PORT" ] && die "SALAMANDER_PORT $SALAMANDER_PORT 与已用端口冲突"
    done
    if [ -n "$HOP_RANGE" ] && [ "$SALAMANDER_PORT" -ge "${HOP_RANGE%-*}" ] && [ "$SALAMANDER_PORT" -le "${HOP_RANGE#*-}" ]; then die "SALAMANDER_PORT 落在端口跳跃段 $HOP_RANGE 内"; fi
    if [ -r /proc/sys/net/ipv4/ip_local_port_range ] && [ "${SKYLINE_DRY:-0}" != 1 ]; then
      read -r elo ehi < /proc/sys/net/ipv4/ip_local_port_range
      [ "$SALAMANDER_PORT" -ge "$elo" ] && [ "$SALAMANDER_PORT" -le "$ehi" ] && die "SALAMANDER_PORT 落在临时端口范围 $elo-$ehi 内"
    fi
  elif [ "$SALAMANDER_ENABLE" = 1 ]; then die "SALAMANDER_ENABLE=1 需要 SALAMANDER_PORT（--salamander-port）"; fi
  case "$ROUTE_MONITOR" in 0|1) ;; *) die "ROUTE_MONITOR 只能 0|1";; esac
  [[ "$MONITOR_KEEP_DAYS" =~ ^[0-9]+$ ]] && [ "$MONITOR_KEEP_DAYS" -ge 1 ] && [ "$MONITOR_KEEP_DAYS" -le 365 ] || die "MONITOR_KEEP_DAYS 应在 1..365"
  [[ "$MONITOR_CALENDAR" =~ ^[A-Za-z0-9*:,./_+\ -]+$ ]] || die "MONITOR_CALENDAR 含非法字符"
  if [ -n "$MONITOR_TARGETS" ]; then
    [[ "$MONITOR_TARGETS" =~ ^[A-Za-z0-9.:-]+(,[A-Za-z0-9.:-]+){0,3}$ ]] || die "MONITOR_TARGETS 格式：逗号分隔的 IP/主机名，最多 4 个"
  fi
  if [ "$ROUTE_MONITOR" = 1 ] && [ -z "$MONITOR_TARGETS" ]; then die "ROUTE_MONITOR=1 需要 MONITOR_TARGETS（--monitor-targets；稳定的运营商骨干/DNS IP，不要用家宽 IP）"; fi
  if [ -n "${STATIC_SOCKS_HOST:-}" ]; then is_valid_port "${STATIC_SOCKS_PORT:-x}" || die "STATIC_SOCKS_PORT 缺失/非法"; fi
}

# ---------- 可选 TCP sysctl（TCP_TUNE）安装 / 移除（启用前的值存到 $SKYLINE_DIR/tcp-tune.orig，关闭时恢复） ----------
TCP_TUNE_KEYS="net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_mtu_probing net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes net.ipv4.tcp_notsent_lowat net.ipv4.tcp_rmem net.ipv4.tcp_wmem"
tcp_tune_install() { # $1 = 渲染好的 99-skyline-tcp.conf
  local k orig="$SKYLINE_DIR/tcp-tune.orig"
  # 只在“尚未调优”时记录原值（旧版把这些行放在 99-skyline-net.conf，运行值已是调优值时不记录，关闭时回落到内核默认值）
  if [ ! -e /etc/sysctl.d/99-skyline-tcp.conf ] && [ ! -e "$orig" ] && [ "$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null)" != 0 ]; then
    mkdir -p "$SKYLINE_DIR"; for k in $TCP_TUNE_KEYS; do printf '%s=%s\n' "$k" "$(sysctl -n "$k" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//')"; done > "$orig"; chmod 600 "$orig"
  fi
  install -m 644 "$1" /etc/sysctl.d/99-skyline-tcp.conf
  sysctl -p /etc/sysctl.d/99-skyline-tcp.conf >/dev/null 2>&1 || warn "  部分 TCP sysctl 未能立即生效（容器内常见）"
}
tcp_tune_remove() { # 删除 99-skyline-tcp.conf 并恢复启用前的值（没有记录时用内核默认值）
  local k v orig="$SKYLINE_DIR/tcp-tune.orig"
  [ -e /etc/sysctl.d/99-skyline-tcp.conf ] || [ -e "$orig" ] || [ "${1:-}" = force ] \
    || [ "$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null)" = 0 ] || return 0   # 最后一项：旧版残留的运行值
  rm -f /etc/sysctl.d/99-skyline-tcp.conf
  declare -A def=([net.ipv4.tcp_slow_start_after_idle]=1 [net.ipv4.tcp_mtu_probing]=0 [net.ipv4.tcp_keepalive_time]=7200
    [net.ipv4.tcp_keepalive_intvl]=75 [net.ipv4.tcp_keepalive_probes]=9 [net.ipv4.tcp_notsent_lowat]=4294967295
    [net.ipv4.tcp_rmem]="4096 131072 6291456" [net.ipv4.tcp_wmem]="4096 16384 4194304")
  for k in $TCP_TUNE_KEYS; do
    v="${def[$k]}"; [ -r "$orig" ] && v=$(awk -F= -v k="$k" '$1==k{print substr($0,length(k)+2)}' "$orig" | tail -1) && [ -n "$v" ] || v="${def[$k]}"
    sysctl -w "$k=$v" >/dev/null 2>&1 || warn "  无法恢复 $k"
  done
  rm -f "$orig"
  # 其它 sysctl.d 文件里若有同名键（例如旧版 99-skyline-net.conf），以文件为准重新加载
  sysctl --system >/dev/null 2>&1 || true
}

# ---------- 可选 fq flow_limit（FQ_FLOW_LIMIT） ----------
# systemd 单元的启用状态，单元不存在时显示“未安装”（systemctl is-enabled 对 disabled/not-found 也返回非 0，不能用 `|| echo`）
unit_enabled_state() {
  local s; s=$(systemctl is-enabled "$1" 2>/dev/null) || true
  case "$s" in ""|not-found) echo 未安装;; *) echo "$s";; esac
}
# 把 `tc -s qdisc show dev X` 的输出（stdin）汇总成每行一个 qdisc：fq 行附 flows_plimit（iproute2 只在非 0 时才打印该字段，
# 所以缺失 = 0；单队列网卡是根 fq、没有 mq，也要显示），mq/noqueue/fq_codel 原样显示。
fq_qdisc_summary() {
  awk 'function flush(){ if (q ~ /^qdisc fq /) print "   " q " | flows_plimit " (p+0) }
       /^qdisc/{ flush(); q=$0; p=0; if ($0 ~ /^qdisc (mq|noqueue|fq_codel) /) print "   " $0; next }
       /flows_plimit/{ for (i=1;i<NF;i++) if ($i=="flows_plimit") p=$(i+1) }
       END{ flush() }' \
  | sed -E 's/ (quantum|initial_quantum|refill_delay|timer_slack|horizon|low_rate_threshold|ce_threshold)[^ ]* [^ ]*//g'
}
# 安装/移除 skyline-fq-tune（oneshot，开机 network-online 之后跑一次；ExecStop 恢复内核默认 100）
fq_tune_install() { # $1 = 渲染树根
  local bin="${SKYLINE_FQ_BIN:-/usr/local/sbin/skyline-fq-tune.sh}"
  local unit="${SKYLINE_FQ_UNIT:-/etc/systemd/system/skyline-fq-tune.service}"
  local need_restart=1
  if [ -f "$bin" ] && [ -f "$unit" ] && \
     cmp -s "$1/usr/local/sbin/skyline-fq-tune.sh" "$bin" && \
     cmp -s "$1/etc/systemd/system/skyline-fq-tune.service" "$unit" && \
     systemctl is-active --quiet skyline-fq-tune.service 2>/dev/null && \
     "$bin" status >/dev/null 2>&1; then
    need_restart=0
  fi
  install -m 700 "$1/usr/local/sbin/skyline-fq-tune.sh" "$bin"
  install -m 644 "$1/etc/systemd/system/skyline-fq-tune.service" "$unit"
  systemctl daemon-reload
  systemctl enable skyline-fq-tune.service >/dev/null 2>&1
  if [ "$need_restart" = 1 ]; then
    systemctl restart skyline-fq-tune.service || { warn "  skyline-fq-tune 应用失败（容器/虚拟网卡无 fq 时常见）"; return 1; }
  fi
}
fq_tune_remove() {
  if [ -e /etc/systemd/system/skyline-fq-tune.service ]; then
    systemctl disable --now skyline-fq-tune.service >/dev/null 2>&1 || true   # ExecStop = reset → flow_limit 100
    rm -f /etc/systemd/system/skyline-fq-tune.service /usr/local/sbin/skyline-fq-tune.sh
    systemctl daemon-reload
  fi
}

# ---------- 可选网卡多核 RPS + netdev_budget（RPS_TUNE） ----------
RPS_TUNE_KEYS="net.core.rps_sock_flow_entries net.core.netdev_budget net.core.netdev_budget_usecs"
rps_tune_install() { # $1 = 渲染树根
  local k orig="$SKYLINE_DIR/rps-tune.orig"
  if [ ! -e /etc/sysctl.d/99-skyline-rps.conf ] && [ ! -e "$orig" ] && [ "$(sysctl -n net.core.rps_sock_flow_entries 2>/dev/null || echo 0)" = 0 ]; then
    mkdir -p "$SKYLINE_DIR"
    for k in $RPS_TUNE_KEYS; do
      printf '%s=%s\n' "$k" "$(sysctl -n "$k" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//')"
    done > "$orig"
    chmod 600 "$orig"
  fi
  install -m 644 "$1/etc/sysctl.d/99-skyline-rps.conf" /etc/sysctl.d/99-skyline-rps.conf
  sysctl -p /etc/sysctl.d/99-skyline-rps.conf >/dev/null 2>&1 || warn "  部分 RPS sysctl 未能立即生效（容器内常见）"
  local need_restart=1
  if [ -f /usr/local/sbin/skyline-rps.sh ] && [ -f /etc/systemd/system/skyline-rps.service ] && \
     cmp -s "$1/usr/local/sbin/skyline-rps.sh" /usr/local/sbin/skyline-rps.sh && \
     cmp -s "$1/etc/systemd/system/skyline-rps.service" /etc/systemd/system/skyline-rps.service && \
     systemctl is-active --quiet skyline-rps.service 2>/dev/null && \
     /usr/local/sbin/skyline-rps.sh status >/dev/null 2>&1; then
    need_restart=0
  fi
  install -m 700 "$1/usr/local/sbin/skyline-rps.sh" /usr/local/sbin/skyline-rps.sh
  install -m 644 "$1/etc/systemd/system/skyline-rps.service" /etc/systemd/system/skyline-rps.service
  systemctl daemon-reload
  systemctl enable skyline-rps.service >/dev/null 2>&1
  if [ "$need_restart" = 1 ]; then
    systemctl restart skyline-rps.service || { warn "  skyline-rps 应用失败（容器/只读 sysfs 时常见）"; return 1; }
  fi
}
rps_tune_remove() {
  if [ -e /etc/systemd/system/skyline-rps.service ]; then
    systemctl disable --now skyline-rps.service >/dev/null 2>&1 || true   # ExecStop = reset 归零 rps_cpus / rps_flow_cnt
    rm -f /etc/systemd/system/skyline-rps.service /usr/local/sbin/skyline-rps.sh
    systemctl daemon-reload
  elif [ -x /usr/local/sbin/skyline-rps.sh ]; then
    /usr/local/sbin/skyline-rps.sh reset >/dev/null 2>&1 || true
    rm -f /usr/local/sbin/skyline-rps.sh
  else
    rm -f /usr/local/sbin/skyline-rps.sh
  fi
  local k v orig="$SKYLINE_DIR/rps-tune.orig"
  [ -e /etc/sysctl.d/99-skyline-rps.conf ] || [ -e "$orig" ] || [ "${1:-}" = force ] || return 0
  rm -f /etc/sysctl.d/99-skyline-rps.conf
  declare -A def=([net.core.rps_sock_flow_entries]=0 [net.core.netdev_budget]=300 [net.core.netdev_budget_usecs]=2000)
  for k in $RPS_TUNE_KEYS; do
    v="${def[$k]}"
    [ -r "$orig" ] && v=$(awk -F= -v k="$k" '$1==k{print substr($0,length(k)+2)}' "$orig" | tail -1) && [ -n "$v" ] || v="${def[$k]}"
    sysctl -w "$k=$v" >/dev/null 2>&1 || warn "  无法恢复 $k"
  done
  rm -f "$orig"
  sysctl --system >/dev/null 2>&1 || true
}

# ---------- 每晚回程监测（ROUTE_MONITOR）：nexttrace 官方 release，sha256 钉死 ----------
nexttrace_install() {
  local want="${NEXTTRACE_BIN_SHA256_AMD64:-}" url="${NEXTTRACE_URL_AMD64:-}" t
  [ -n "$want" ] && [ -n "$url" ] || die "config/versions.env 缺 NEXTTRACE_* 钉死"
  [ "$(uname -m)" = x86_64 ] || die "nexttrace 钉死只有 amd64"
  if [ -x /usr/local/bin/nexttrace ] && [ "$(sha256sum /usr/local/bin/nexttrace | cut -d' ' -f1)" = "$want" ]; then return 0; fi
  t=$(mktemp); curl -fsSL --retry 3 -o "$t" "$url" || { rm -f "$t"; die "下载 nexttrace 失败"; }
  [ "$(sha256sum "$t" | cut -d' ' -f1)" = "$want" ] || { rm -f "$t"; die "nexttrace sha256 不匹配（未安装）"; }
  install -m 755 "$t" /usr/local/bin/nexttrace; rm -f "$t"
}

# ---------- 主机精简 / 稳定性（SWAP_MB / JOURNAL_MAX / LEAN_SERVICES / OOMScoreAdjust）----------
# deploy-skyline.sh 与 tools/apply-host-tune.sh 共用。全部幂等；变量为默认值时什么都不做（不会撤销用户自己建的 swap 等）。
SKYLINE_SWAPFILE=/swapfile-skyline
swap_apply() { # $1 = 渲染树根
  if [ "${SWAP_MB:-0}" != 0 ]; then
    local cur=0; [ -e "$SKYLINE_SWAPFILE" ] && cur=$(( $(stat -c %s "$SKYLINE_SWAPFILE") / 1048576 ))
    if [ "$cur" != "$SWAP_MB" ]; then
      swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SKYLINE_SWAPFILE" && swapoff "$SKYLINE_SWAPFILE"
      rm -f "$SKYLINE_SWAPFILE"
      local avail; avail=$(df -Pm / | awk 'NR==2{print $4}')
      [ "$avail" -gt $((SWAP_MB + 2048)) ] || { warn "  磁盘剩余 ${avail}MB 不足，未创建 swap"; return 0; }
      fallocate -l "${SWAP_MB}M" "$SKYLINE_SWAPFILE" 2>/dev/null || dd if=/dev/zero of="$SKYLINE_SWAPFILE" bs=1M count="$SWAP_MB" status=none
      chmod 600 "$SKYLINE_SWAPFILE"; mkswap "$SKYLINE_SWAPFILE" >/dev/null
    fi
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SKYLINE_SWAPFILE" || swapon "$SKYLINE_SWAPFILE" || warn "  swapon 失败（容器/特殊文件系统？）"
    grep -qE "^${SKYLINE_SWAPFILE}[[:space:]]" /etc/fstab || echo "$SKYLINE_SWAPFILE none swap sw 0 0" >> /etc/fstab
    install -m 644 "$1/etc/sysctl.d/99-skyline-swap.conf" /etc/sysctl.d/99-skyline-swap.conf
    sysctl -p /etc/sysctl.d/99-skyline-swap.conf >/dev/null 2>&1 || true
  elif [ -e "$SKYLINE_SWAPFILE" ] || [ -e /etc/sysctl.d/99-skyline-swap.conf ]; then   # 只撤销本工具包建的 swap
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SKYLINE_SWAPFILE" && swapoff "$SKYLINE_SWAPFILE"
    sed -i "\#^${SKYLINE_SWAPFILE}[[:space:]]#d" /etc/fstab; rm -f "$SKYLINE_SWAPFILE" /etc/sysctl.d/99-skyline-swap.conf
    sysctl -w vm.swappiness=60 >/dev/null 2>&1; sysctl --system >/dev/null 2>&1 || true
  fi
}
journald_apply() { # $1 = 渲染树根；内容变化时才重启 journald 并按上限清理
  local dst=/etc/systemd/journald.conf.d/50-skyline.conf
  if [ -n "${JOURNAL_MAX:-}" ]; then
    mkdir -p /etc/systemd/journald.conf.d
    cmp -s "$1$dst" "$dst" && return 0
    install -m 644 "$1$dst" "$dst"
  else
    [ -e "$dst" ] || return 0; rm -f "$dst"
  fi
  systemctl restart systemd-journald
  [ -n "${JOURNAL_MAX:-}" ] && journalctl --vacuum-size="$JOURNAL_MAX" >/dev/null 2>&1 || true
}
LEAN_UNITS="multipathd.service multipathd.socket apport.service"
lean_apply() { # LEAN_SERVICES=1：停用 VPS 用不到的服务（有多路径设备时保留 multipathd）；=0 且曾由本工具停用 → 恢复
  local mark="$SKYLINE_DIR/lean-services.disabled" u
  if [ "${LEAN_SERVICES:-0}" = 1 ]; then
    : > "$mark.tmp"
    for u in $LEAN_UNITS; do
      systemctl cat "$u" >/dev/null 2>&1 || continue
      case "$u" in multipathd*) command -v multipath >/dev/null 2>&1 && [ -n "$(multipath -ll 2>/dev/null)" ] && { warn "  检测到多路径设备，保留 $u"; continue; };; esac
      if systemctl is-enabled --quiet "$u" 2>/dev/null || systemctl is-active --quiet "$u" 2>/dev/null; then
        systemctl disable --now "$u" >/dev/null 2>&1 && echo "$u" >> "$mark.tmp"
      fi
    done
    cat "$mark.tmp" >> "$mark" 2>/dev/null; rm -f "$mark.tmp"; sort -u -o "$mark" "$mark"; chmod 600 "$mark"
  elif [ -s "$mark" ]; then
    while read -r u; do systemctl enable --now "$u" >/dev/null 2>&1 || warn "  无法恢复 $u"; done < "$mark"
    rm -f "$mark"
  fi
}
oom_live_apply() { # 已在运行的 skyline-box / skyline-ws 进程立即套用 unit 里的 OOMScoreAdjust（unit 改动本身要下次启动才生效；这里不重启）
  local s pid want
  for s in skyline-box skyline-ws; do
    pid=$(systemctl show "$s" -p MainPID --value 2>/dev/null); [ -n "$pid" ] && [ "$pid" != 0 ] || continue
    want=$(systemctl show "$s" -p OOMScoreAdjust --value 2>/dev/null); [ -n "$want" ] || continue
    echo "$want" > "/proc/$pid/oom_score_adj" 2>/dev/null || warn "  无法设置 $s oom_score_adj"
  done
}
