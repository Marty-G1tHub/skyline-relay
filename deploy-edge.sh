#!/usr/bin/env bash
# skyline-relay 一键部署
#   一条命令装全套（全新 Ubuntu 上 `./deploy-edge.sh --ssh-port <端口>` 即可，全部默认值 = 作者线上状态）：
#   Xray HY2（UDP 443 + 备用 UDP 24443，masquerade 反代真实 HTTP/3 站点，LE 证书 <IP>.sslip.io + 续期/到期告警）
#   + 端口跳跃（UDP 25000-29999 → 443，nft inet edge_nat）+ 独立普通 TLS/WS 备用（默认 quick 临时测试；REALITY 仅明确选择）
#   + WARP 本地代理 127.0.0.1:40000（AI 域名 TCP→WARP / UDP 丢弃，Xray 与 sing-box 都 fail-closed；可选 --google-via-warp 把 Google 全家也这样处理）
#   + nftables 默认拒绝 + Fail2ban + SSH 加固 + sysctl 调优 + unattended-upgrades
#   结束时自动：verify-edge.sh（含 REALITY 与 HY2 的回环客户端端到端）→ gen-clients.sh（客户端文件写到 /root/edge/clients，权限 600）
# 幂等：可重复运行；已满足的步骤跳过。必须 root，在目标 VPS 上运行（Ubuntu 22.04/24.04，Debian 12）。
# 用法见 ./deploy-edge.sh --help 与 README.md
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source=lib/common.sh
. ./lib/common.sh

usage() { cat <<'USAGE'
deploy-edge.sh [选项]   （也可用同名大写环境变量，如 SSH_PORT=40022 ./deploy-edge.sh）

  --server-ip IP          服务器公网 IP（默认自动探测）
  --domain NAME           证书域名（默认 <IP 用-连接>.sslip.io）
  --ssh-port N|random     新 SSH 端口（默认 random：首次随机，之后沿用 state.env）
  --hy2-port N            HY2 UDP 端口（默认 443）
  --hy2-password STR      HY2 密码（默认：已有则沿用，否则生成 40 位 hex，存 /root/edge/secrets）
  --static-socks H:P[:U:PASS]   可选：固定 SOCKS5 上游，Claude/Anthropic 固定走它（fail-closed）
  --acme-email MAIL       Let's Encrypt 账号邮箱（默认 admin@<domain>）
  --fallback-port N       HY2 备用 UDP 端口（全新部署默认 24443）；验证 443 OK 后可用 tools/drop-fallback.sh 删除
  --no-fallback           全新部署时不开备用端口
  --with-subscription     可选：在 TCP 443 上开订阅端点（随机 token 路径，复用现有证书）；与 REALITY 互斥——不显式指定 --with-reality 时自动关闭 REALITY
  --close-ssh22           关闭旧 SSH 22（默认只在“当前正通过新端口连接”或 state 已记录关闭时才关）
  --masq proxy|string|none  HY2 伪装（默认 proxy：被探测时反代到真实 HTTP/3 站点，见 --masq-url）
  --masq-url URL          proxy 模式的反代目标（默认 https://www.wikipedia.org）
  --access-log on|off     xray 访问日志（默认 off：不记录谁访问了什么；排障时可临时 on）
  --hop-range A-B         端口跳跃：把 UDP A-B 重定向到 HY2 端口，并在客户端配置里附加 -HOP 节点（全新部署默认 25000-29999）
  --no-hop                全新部署时不开端口跳跃
  --extra-tcp-ports L     额外放行的入站 TCP 端口（逗号分隔，如 9527）；写入 nft inet edge 并记入 state.env，重跑保持（给同机其它服务用，如测速端）
  --extra-udp-ports L     额外放行的入站 UDP 端口（逗号分隔）
  --no-extra-ports        清空额外放行端口
  --no-subscription       停用并关闭已启用的订阅端点（切到 REALITY 前用）
  --with-reality          在 TCP 443 上开 VLESS+REALITY（由 sing-box 提供，sb-reality.service）。全新部署默认关闭，仅用户明确要求时启用；与 --with-subscription 互斥
  --no-reality            不新增 REALITY（已有状态不因新默认自动改变）
  --ws-backup MODE        新装备用：quick（默认，临时）|domain|off；不卸载已有备用
  --ws-hostname HOST      domain 模式已配置的 HTTPS/CDN 入口域名
  --reality-port N        REALITY 的 TCP 监听端口（默认 443；例如 443 被运营商 SYN-ACK 干扰时换 8443）；非 443 时 nft 自动放行该端口，443/tcp 仍保持放行（证书签发/续期用），并记入 state.env
  --reality-dest HOST     REALITY 伪装目标（默认 addons.mozilla.org，须支持 TLS1.3+h2）
  --google-via-warp       Google 全家域名（config/google-domains.txt：google.* / googleapis / gstatic / YouTube / Play / Firebase 等）也走 WARP：
                          TCP → WARP（fail-closed），UDP/QUIC 丢弃（WARP SOCKS 不支持 UDP，客户端回落 TCP）；HY2 与 REALITY 都生效。
                          用于 Google 把 VPS IP 判成中国大陆（google.com 跳 google.com.hk、手机 Gemini App 报“所在地区不支持”）。记入 state.env 的 GOOGLE_VIA_WARP，重跑保持
  --no-google-via-warp    关闭上面的选项（默认关闭；只有 AI 域名走 WARP）
  以下三项默认全部关闭、互相独立（记入 state.env，重跑保持；已部署机器单独开关用 tools/apply-stream-tune.sh，不动 sshd/fail2ban/nft）：
  --stream-tune           通用长连接保活（行情/WebSocket 等长时间挂着的连接）：Xray connIdle 1800s、两核 TCP keepalive 30s/15s。STREAM_TUNE
  --no-stream-tune        关闭
  --tcp-tune              通用 TCP sysctl（/etc/sysctl.d/99-edge-tcp.conf：空闲不慢启动、MTU 探测、keepalive、16MB 缓冲上限）。TCP_TUNE
  --no-tcp-tune           关闭（删文件并恢复启用前的 sysctl 值）
  --rithmic-pin           Rithmic/ATAS 专用：config/direct-pin-*.txt 钉死本机 direct（排在 WARP 规则前），
                          gen-clients.sh 另出电脑优化版 openclash-rithmic.yaml（规则指向 PROXY）。不用 Rithmic 不要开。RITHMIC_PIN
  --no-rithmic-pin        关闭
  --ai-ip-rules           启用 AI 目的 IP 兜底规则（读取 $EDGE_DIR/ai-ips.txt，用 tools/gen-ai-ips.sh 生成）
  --no-auto-updates       不启用 unattended-upgrades（默认启用：仅安全更新、不自动重启、不动 cloudflare-warp）
  --no-ssh-hardening      不写 sshd 加固 drop-in（X11/转发/MaxAuthTries/LoginGraceTime/ClientAlive）
  --key-only              关闭 SSH 密码/键盘交互登录、root 仅允许密钥（写 sshd_config.d/05-key-only.conf；记入 state.env，重跑保持）。
                          安全闸：root 的 authorized_keys 必须有有效公钥，否则拒绝；重载 sshd 时挂 systemd-run 自动回滚定时器，
                          用临时密钥开一条全新会话验证成功、并确认密码登录被拒后才取消定时器；任一步失败立即回滚
  --no-key-only           恢复密码登录（删除 05-key-only.conf，记入 state.env）
  --provider NAME         服务商名（如 MyVPS）：客户端节点名加前缀，并额外产出 NAME.yaml / NAME.json / NAME-hy2.txt 交付副本（记入 state.env）
  --up-mbps N / --down-mbps N  客户端 HY2 声明带宽（默认 0/0 = 不写，客户端走 BBR，推荐；>0 = Brutal 固定速率，只适合确知瓶颈带宽的线路；记入 state.env）
  --hop-interval S        客户端端口跳跃间隔：30（默认，固定秒数）或 20-60（随机区间，需 mihomo>=1.19.24 / sing-box>=1.14.0；旧客户端会报错）。HOP_INTERVAL
  --fq-flow-limit N       开机后把网卡 fq qdisc 的 flow_limit 调到 N（推荐 1000；内核默认 100，HY2 单流突发易被 fq 丢包）。FQ_FLOW_LIMIT；单独开关用 tools/apply-fq-tune.sh
  --no-fq-flow-limit      关闭（停用 edge-fq-tune 并恢复 100）
  --reality-dest-backup HOST  记录 REALITY 备用伪装目标（不切换；tools/switch-reality-dest.sh --apply 一键切换）。REALITY_DEST_BACKUP
  --salamander-port N     准备 HY2+Salamander 冷备（独立服务 xray-salamander + 独立 UDP 端口；默认不启用、端口不开）。SALAMANDER_PORT
  --salamander-enable / --salamander-disable  冷备启用（服务运行 + nft 放行）/ 停用。SALAMANDER_ENABLE；单独开关用 tools/salamander.sh
  --no-salamander         移除冷备（停服务、删配置；SALAMANDER_PORT 清空）
  --route-monitor         每晚回程监测（nexttrace 官方版 sha256 钉死 + ping；/root/edge/monitor，保留 30 天）。ROUTE_MONITOR；需要 --monitor-targets
  --monitor-targets L     监测目标，逗号分隔（稳定的运营商骨干/DNS IP，不要用家宽 IP）
  --monitor-calendar C    systemd OnCalendar（默认 "*-*-* 21:00:00 Asia/Shanghai"）   --no-route-monitor  关闭
  --cert-alert-days N     证书剩余天数低于 N 时 edge-cert-check 告警（默认 14）
  --cert-renew-at HH:MM   证书续期 cron 时刻（北京时间，每天一次；默认 04:07）。CERT_RENEW_AT
  --reality-client-pq     OpenClash yaml 主 REALITY 节点也开 X25519MLKEM768（与真 Chrome 一致）。REALITY_CLIENT_PQ
  --client-health S,MS    自动切换组健康检查间隔(秒),超时(毫秒)（默认 300,3000；推荐 120,1500）。CLIENT_HEALTH_INTERVAL/TIMEOUT
  --monitor-geoip 0|1     回程监测是否查在线 GeoIP（默认 1；0 = 不把跳点/目标发给第三方）。MONITOR_GEOIP
  --monitor-random-delay S  回程监测随机延迟秒数（默认 0；推荐 1800）。MONITOR_RANDOM_DELAY
  --swap-mb N             建 N MB swap 文件 + swappiness=10（默认 0 = 不动；1GB 内存的机器推荐 512）。SWAP_MB
  --journal-max SIZE      journald 日志上限（如 50M；默认不动）。JOURNAL_MAX
  --lean-services / --no-lean-services  停用 / 恢复 multipathd、apport（VPS 用不到；省内存）。LEAN_SERVICES
  --skip-cert             不申请 Let's Encrypt，改用自签名证书（容器/测试/无公网场景）
  --skip-warp             不安装 WARP（AI TCP 规则仍指向 127.0.0.1:40000 → fail-closed，AI 站点将不可达）
  --skip-ssh              不改 sshd（不动 SSH 端口；nftables 仍放行 --ssh-port）
  --dry-run               只渲染配置到 --render-dir 并做 xray -test / sing-box check / nft -c，不改系统、不联网
  --render-dir DIR        dry-run 输出目录（默认 ./out/render）
  -h, --help
USAGE
}

SSH_HARDEN=1; KEY_ONLY_OFF=0
DRY_RUN=0; SKIP_CERT=0; SKIP_WARP=0; SKIP_SSH=0; CLOSE22_FLAG=0; RENDER_DIR="./out/render"
ssh_port_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --server-ip) SERVER_IP="$2"; shift 2;;
    --domain) DOMAIN="$2"; shift 2;;
    --ssh-port) ssh_port_arg="$2"; shift 2;;
    --hy2-port) HY2_PORT="$2"; shift 2;;
    --hy2-password) HY2_PASSWORD="$2"; shift 2;;
    --static-socks)
      IFS=: read -r STATIC_SOCKS_HOST STATIC_SOCKS_PORT _u _p <<<"$2"; [ -n "${_u:-}" ] && STATIC_SOCKS_USER="$_u"; [ -n "${_p:-}" ] && STATIC_SOCKS_PASS="$_p"; shift 2;;
    --acme-email) ACME_EMAIL="$2"; shift 2;;
    --fallback-port) FALLBACK_PORT="$2"; shift 2;;
    --with-subscription) WITH_SUB=1; shift;;
    --no-subscription) WITH_SUB=0; NO_SUB=1; shift;;
    --close-ssh22) CLOSE22_FLAG=1; shift;;
    --masq) MASQ_MODE="$2"; shift 2;;
    --masq-url) MASQ_URL="$2"; shift 2;;
    --access-log) ACCESS_LOG="$2"; shift 2;;
    --hop-range) HOP_RANGE="$2"; shift 2;;
    --ws-backup) WS_BACKUP_MODE="$2"; shift 2;;
    --ws-hostname) WS_HOSTNAME="$2"; shift 2;;
    --with-reality) REALITY_ENABLE=1; shift;;
    --no-reality) REALITY_ENABLE=0; shift;;
    --extra-tcp-ports) EXTRA_TCP_PORTS="$2"; shift 2;;
    --extra-udp-ports) EXTRA_UDP_PORTS="$2"; shift 2;;
    --no-extra-ports) EXTRA_TCP_PORTS=""; EXTRA_UDP_PORTS=""; shift;;
    --no-fallback) FALLBACK_PORT=""; shift;;
    --no-hop) HOP_RANGE=""; shift;;
    --reality-dest) REALITY_DEST="$2"; shift 2;;
    --reality-port) REALITY_PORT="$2"; shift 2;;
    --ai-ip-rules) AI_IP_RULES=1; shift;;
    --google-via-warp) GOOGLE_VIA_WARP=1; shift;;
    --no-google-via-warp) GOOGLE_VIA_WARP=0; shift;;
    --stream-tune) STREAM_TUNE=1; shift;;
    --no-stream-tune) STREAM_TUNE=0; shift;;
    --tcp-tune) TCP_TUNE=1; shift;;
    --no-tcp-tune) TCP_TUNE=0; shift;;
    --rithmic-pin) RITHMIC_PIN=1; shift;;
    --no-rithmic-pin) RITHMIC_PIN=0; shift;;
    --no-auto-updates) AUTO_UPDATES=0; shift;;
    --no-ssh-hardening) SSH_HARDEN=0; shift;;
    --provider) PROVIDER_NAME="$2"; export PROVIDER_NAME; shift 2;;
    --up-mbps) UP_MBPS="$2"; shift 2;;
    --hop-interval) HOP_INTERVAL="$2"; shift 2;;
    --fq-flow-limit) FQ_FLOW_LIMIT="$2"; shift 2;;
    --no-fq-flow-limit) FQ_FLOW_LIMIT=0; shift;;
    --reality-dest-backup) REALITY_DEST_BACKUP="$2"; shift 2;;
    --salamander-port) SALAMANDER_PORT="$2"; shift 2;;
    --salamander-enable) SALAMANDER_ENABLE=1; shift;;
    --salamander-disable) SALAMANDER_ENABLE=0; shift;;
    --no-salamander) SALAMANDER_PORT=""; SALAMANDER_ENABLE=0; shift;;
    --route-monitor) ROUTE_MONITOR=1; shift;;
    --no-route-monitor) ROUTE_MONITOR=0; shift;;
    --monitor-targets) MONITOR_TARGETS="$2"; shift 2;;
    --monitor-calendar) MONITOR_CALENDAR="$2"; shift 2;;
    --down-mbps) DOWN_MBPS="$2"; shift 2;;
    --key-only) KEY_ONLY=1; shift;;
    --no-key-only) KEY_ONLY=0; KEY_ONLY_OFF=1; shift;;
    --cert-alert-days) CERT_ALERT_DAYS="$2"; shift 2;;
    --cert-renew-at) CERT_RENEW_AT="$2"; shift 2;;
    --reality-client-pq) REALITY_CLIENT_PQ=1; shift;;
    --client-health) CLIENT_HEALTH_INTERVAL="${2%,*}"; CLIENT_HEALTH_TIMEOUT="${2#*,}"; shift 2;;
    --monitor-geoip) MONITOR_GEOIP="$2"; shift 2;;
    --monitor-random-delay) MONITOR_RANDOM_DELAY="$2"; shift 2;;
    --swap-mb) SWAP_MB="$2"; shift 2;;
    --journal-max) JOURNAL_MAX="$2"; shift 2;;
    --lean-services) LEAN_SERVICES=1; shift;;
    --no-lean-services) LEAN_SERVICES=0; shift;;
    --skip-cert) SKIP_CERT=1; shift;;
    --skip-warp) SKIP_WARP=1; shift;;
    --skip-ssh) SKIP_SSH=1; shift;;
    --dry-run) DRY_RUN=1; shift;;
    --render-dir) RENDER_DIR="$2"; shift 2;;
    -h|--help) usage; exit 0;;
    *) usage; die "未知参数: $1";;
  esac
done
# 环境变量形式的 SSH_PORT
[ -n "$ssh_port_arg" ] && SSH_PORT="$ssh_port_arg"
[ "${SSH_PORT:-}" = random ] && unset SSH_PORT

[ "$DRY_RUN" = 1 ] || { [ "$(id -u)" -eq 0 ] || die "需要 root"; }
[ "$DRY_RUN" = 1 ] && EDGE_DIR="${EDGE_DIR_DRY:-$(mktemp -d)}" && STATE_FILE="$EDGE_DIR/state.env" && SECRETS_FILE="$EDGE_DIR/secrets"
load_state
# 一键默认值（只在“全新部署”= 还没有 state.env 时生效；已部署的机器保持 state 里记录的选择，所以用过 drop-fallback / 关过跳跃的不会被重新打开）：
#   HY2 主力：备用端口 24443、端口跳跃 25000-29999；REALITY 仅显式开启；普通 TLS/WS 备用默认 quick 临时模式。
#   显式传了对应参数/--no-* 的以参数为准（用 ${VAR+x} 区分“没设”与“设成空”）。
if [ ! -r "$STATE_FILE" ]; then
  [ -z "${FALLBACK_PORT+x}" ] && FALLBACK_PORT=24443
  [ -z "${HOP_RANGE+x}" ] && HOP_RANGE=25000-29999
  [ -n "${REALITY_ENABLE+x}" ] || REALITY_ENABLE=0
  [ -n "${WS_BACKUP_MODE+x}" ] || WS_BACKUP_MODE=quick
fi

# ---------- 预检 ----------
OS_ID=""; OS_VER=""; OS_CODENAME=""
if [ -r /etc/os-release ]; then OS_ID=$(. /etc/os-release; echo "$ID"); OS_VER=$(. /etc/os-release; echo "$VERSION_ID"); OS_CODENAME=$(. /etc/os-release; echo "${VERSION_CODENAME:-}"); fi
if [ "$DRY_RUN" = 0 ]; then
  case "$OS_ID:$OS_VER" in
    ubuntu:22.04|ubuntu:24.04|debian:12) ;;
    *) die "不支持的系统 $OS_ID $OS_VER（支持 Ubuntu 22.04/24.04、Debian 12）";;
  esac
  case "$(uname -m)" in x86_64|amd64) ;; *) die "目前只钉了 x86_64 的版本与校验值（当前 $(uname -m)）";; esac
  [ -d /run/systemd/system ] || die "需要 systemd 运行中的系统（容器请用 systemd 容器，如 systemd-nspawn --boot）"
  need_cmd apt-get
fi

# 参数落定
if [ -z "${SERVER_IP:-}" ] && [ "$DRY_RUN" = 1 ]; then SERVER_IP=203.0.113.10; fi   # 文档保留地址，仅 dry-run 默认
if [ "$DRY_RUN" = 1 ]; then command -v openssl >/dev/null || die "需要 openssl"; fi
if [ "$DRY_RUN" = 0 ]; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl openssl jq ca-certificates iproute2 python3 >/dev/null
fi
resolve_params
log "Policy: HY2 primary; TLS/WS backup=$WS_BACKUP_MODE; REALITY=$REALITY_ENABLE"
if [ -z "${SSH_PORT:-}" ]; then SSH_PORT=$(pick_random_ssh_port); log "SSH 端口随机选定: $SSH_PORT"; fi
is_valid_port "$SSH_PORT" || die "SSH_PORT 非法: $SSH_PORT"
case "$SSH_PORT" in 22) die "SSH_PORT 不能是 22";; "$HY2_PORT") die "SSH_PORT 不能等于 HY2_PORT";; 443) die "SSH_PORT 不能是 443";; esac
if [ -z "${HY2_PASSWORD:-}" ]; then HY2_PASSWORD=$(rand_hex 20); log "已生成 HY2 密码（保存在 $SECRETS_FILE）"; fi
if [ "${WITH_SUB:-0}" = 1 ] && [ -z "${SUB_TOKEN:-}" ]; then SUB_TOKEN=$(rand_token); fi
if [ "$REALITY_ENABLE" = 1 ]; then reality_keygen; log "REALITY 参数已就绪（私钥在 $SECRETS_FILE）"; fi
if [ -n "$SALAMANDER_PORT" ] && [ -z "${SALAMANDER_PASSWORD:-}" ]; then SALAMANDER_PASSWORD=$(rand_hex 20); log "已生成 Salamander 混淆密码（保存在 $SECRETS_FILE）"; fi
[ "$SKIP_WARP" = 1 ] && warn "--skip-warp: AI 流量将 fail-closed（不可达），直到安装 WARP"
[ "$SKIP_WARP" = 1 ] && [ "$GOOGLE_VIA_WARP" = 1 ] && warn "--skip-warp + --google-via-warp: Google 全家也将 fail-closed（不可达），直到安装 WARP"
[ "$GOOGLE_VIA_WARP" = 1 ] && log "Google 全家域名走 WARP（TCP，fail-closed；UDP/QUIC 丢弃）：config/google-domains.txt"
CERT_DIR="/etc/xray/certs/$DOMAIN"
SUB_ROOT="/var/lib/edge-sub"

# SSH 过渡状态: 默认保留 22 直到确认新端口可用
SSH_TRANSITION=1
conn_port="${SSH_CONNECTION:-}"; conn_port="${conn_port##* }"
if [ "$CLOSE22_FLAG" = 1 ] || [ "${SSH_CLOSED:-0}" = 1 ] || { [ -n "${SSH_CONNECTION:-}" ] && [ "$conn_port" = "$SSH_PORT" ]; } || [ "$SKIP_SSH" = 1 ]; then
  SSH_TRANSITION=0
fi
[ "$SKIP_SSH" = 1 ] && SSH_TRANSITION=0

# ---------- dry-run ----------
if [ "$DRY_RUN" = 1 ]; then
  step "dry-run: 渲染到 $RENDER_DIR"
  export SSH_TRANSITION
  render_all "$RENDER_DIR"
  log "渲染完成。校验："
  if command -v xray >/dev/null; then
    # 配置里引用了 /etc/xray/certs 与 /var/log/xray（dry-run 机器上不存在）→ 用临时目录 + 临时自签证书做 -test
    _td=$(mktemp -d); mkdir -p "$_td/certs/$DOMAIN" "$_td/log"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=$DOMAIN" \
      -keyout "$_td/certs/$DOMAIN/key.pem" -out "$_td/certs/$DOMAIN/fullchain.pem" 2>/dev/null
    sed -e "s#/etc/xray/certs#$_td/certs#g" -e "s#/var/log/xray#$_td/log#g" "$RENDER_DIR/usr/local/etc/xray/config.json" > "$_td/c.json"
    xray run -test -config "$_td/c.json" >"$_td/out" 2>&1 || { cat "$_td/out" >&2; rm -rf "$_td"; die "xray -test (config.json) 失败"; }
    log "  xray -test OK (config.json)"
    if [ -f "$RENDER_DIR/usr/local/etc/xray/salamander.json" ]; then
      sed -e "s#/etc/xray/certs#$_td/certs#g" -e "s#/var/log/xray#$_td/log#g" "$RENDER_DIR/usr/local/etc/xray/salamander.json" > "$_td/s.json"
      xray run -test -config "$_td/s.json" >"$_td/out" 2>&1 || { cat "$_td/out" >&2; rm -rf "$_td"; die "xray -test (salamander.json) 失败"; }
      log "  xray -test OK (salamander.json)"
    fi
    rm -rf "$_td"
  else warn "  未安装 xray，跳过 xray -test"; fi
  if [ -f "$RENDER_DIR/etc/sing-box-reality/config.json" ]; then
    if command -v sing-box >/dev/null; then
      sing-box check -c "$RENDER_DIR/etc/sing-box-reality/config.json" >"$EDGE_DIR/sbc.out" 2>&1 || { cat "$EDGE_DIR/sbc.out" >&2; die "sing-box check (REALITY) 失败"; }
      log "  sing-box check OK (REALITY)"
    else warn "  未安装 sing-box，跳过 sing-box check"; fi
  fi
  if command -v nft >/dev/null; then if [ "$(id -u)" -ne 0 ]; then warn "  非 root，跳过 nft -c"; else nft -c -f "$RENDER_DIR/etc/nftables.conf" && log "  nft -c OK" || die "nft -c 失败"; fi; else warn "  未安装 nft，跳过"; fi
  log "dry-run 结束（未改动系统）。SERVER_IP=$SERVER_IP DOMAIN=$DOMAIN SSH_PORT=$SSH_PORT HY2_PORT=$HY2_PORT"
  exit 0
fi

mkdir -p "$EDGE_DIR"; chmod 755 "$EDGE_DIR"
BACKUP_DIR="$EDGE_DIR/backup/$(date +%Y%m%d-%H%M%S)"
CHANGED=0

# install_file SRC DST MODE OWNER:GROUP  —— 内容相同则跳过；不同则备份旧文件再覆盖
install_file() {
  local src="$1" dst="$2" mode="$3" own="${4:-root:root}"
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
    chmod "$mode" "$dst"; chown "$own" "$dst"; return 1
  fi
  if [ -f "$dst" ]; then mkdir -p "$BACKUP_DIR/rootfs$(dirname "$dst")"; cp -p "$dst" "$BACKUP_DIR/rootfs$dst"; else mkdir -p "$BACKUP_DIR"; echo "$dst" >> "$BACKUP_DIR/created.list"; fi
  mkdir -p "$(dirname "$dst")"
  install -m "$mode" -o "${own%%:*}" -g "${own##*:}" "$src" "$dst"
  log "  更新 $dst"; CHANGED=1; return 0
}

# ---------- 渲染一份期望状态 ----------
step "渲染配置 (DOMAIN=$DOMAIN SSH_PORT=$SSH_PORT HY2_PORT=$HY2_PORT 过渡SSH=$SSH_TRANSITION)"
export SSH_TRANSITION SUB_ROOT
R=$(mktemp -d); trap 'rm -rf "$R"' EXIT
render_all "$R"
save_state   # 先落盘参数 + 秘密（后续任何一步失败，重跑也是同样结果）

# ---------- 1. apt 依赖 ----------
step "1/10 安装依赖包"
PKGS="curl unzip socat cron gnupg lsb-release ca-certificates jq openssl iproute2 nftables fail2ban python3-systemd openssh-server"
[ "${WITH_SUB:-0}" = 1 ] && PKGS="$PKGS python3"
[ "${AUTO_UPDATES:-1}" = 1 ] && PKGS="$PKGS unattended-upgrades apt-listchanges"
# shellcheck disable=SC2086
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $PKGS >/dev/null
if dpkg -s ufw >/dev/null 2>&1; then log "  移除 ufw（与 nftables 默认拒绝冲突）"; DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq ufw >/dev/null; fi
systemctl enable --now cron >/dev/null 2>&1 || true
if dpkg -s cloudflare-warp >/dev/null 2>&1; then apt-mark hold cloudflare-warp >/dev/null 2>&1 || true; fi   # WARP 版本钉死：apt upgrade / unattended-upgrades 都不得升级它
if [ "${AUTO_UPDATES:-1}" = 1 ]; then
  step "1b 自动安全更新 (unattended-upgrades: 仅 security、不自动重启)"
  install_file "$R/etc/apt/apt.conf.d/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades 644 || true
  install_file "$R/etc/apt/apt.conf.d/52edge-unattended" /etc/apt/apt.conf.d/52edge-unattended 644 || true
  systemctl enable --now unattended-upgrades.service >/dev/null 2>&1 || true
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
elif [ -e /etc/apt/apt.conf.d/52edge-unattended ]; then warn "  --no-auto-updates：已存在的 52edge-unattended 保持不动"; fi

# ---------- 2. sysctl BBR ----------
step "2/10 BBR + UDP 缓冲/队列/conntrack 调优"
install_file "$R/etc/sysctl.d/99-bbr.conf" /etc/sysctl.d/99-bbr.conf 644 || true
sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1 || warn "  BBR 未能立即生效（容器/内核不支持？）"
install_file "$R/etc/modules-load.d/edge-conntrack.conf" /etc/modules-load.d/edge-conntrack.conf 644 || true
modprobe nf_conntrack >/dev/null 2>&1 || true
install_file "$R/etc/sysctl.d/99-edge-net.conf" /etc/sysctl.d/99-edge-net.conf 644 || true
sysctl -p /etc/sysctl.d/99-edge-net.conf >/dev/null 2>&1 || warn "  部分网络 sysctl 未能立即生效（容器内常见；真机应全部生效）"
# 主机稳定性/精简（默认全关）：SWAP_MB / JOURNAL_MAX / LEAN_SERVICES
swap_apply "$R"; journald_apply "$R"; lean_apply
if [ "$TCP_TUNE" = 1 ]; then tcp_tune_install "$R/etc/sysctl.d/99-edge-tcp.conf"; log "  TCP_TUNE=1: 99-edge-tcp.conf 已应用"
else tcp_tune_remove; fi
if [ "$FQ_FLOW_LIMIT" != 0 ]; then
  for f in usr/local/sbin/edge-fq-tune.sh etc/systemd/system/edge-fq-tune.service; do [ -e "/$f" ] && { mkdir -p "$BACKUP_DIR/rootfs/$(dirname "$f")"; cp -a "/$f" "$BACKUP_DIR/rootfs/$f"; }; done
  fq_tune_install "$R" && log "  FQ_FLOW_LIMIT=$FQ_FLOW_LIMIT: edge-fq-tune 已启用（$(/usr/local/sbin/edge-fq-tune.sh status | tail -1)）"
else fq_tune_remove; fi

# ---------- 3. Xray ----------
step "3/10 Xray $XRAY_VERSION"
getent passwd xray >/dev/null || useradd --system --user-group --no-create-home --home-dir /var/empty --shell /usr/sbin/nologin xray
mkdir -p /var/empty
need_xray=1
if [ -x /usr/local/bin/xray ] && [ "$(sha256sum /usr/local/bin/xray | cut -d' ' -f1)" = "$XRAY_BIN_SHA256_AMD64" ]; then need_xray=0; fi
if [ "$need_xray" = 1 ]; then
  T=$(mktemp -d)
  curl -fsSL --retry 3 -o "$T/xray.zip" "$XRAY_ZIP_URL_AMD64" || die "下载 Xray 失败"
  [ "$(sha256sum "$T/xray.zip" | cut -d' ' -f1)" = "$XRAY_ZIP_SHA256_AMD64" ] || die "Xray zip sha256 校验失败（版本钉死，拒绝安装）"
  unzip -q -o "$T/xray.zip" -d "$T/x"
  [ "$(sha256sum "$T/x/xray" | cut -d' ' -f1)" = "$XRAY_BIN_SHA256_AMD64" ] || die "xray 二进制 sha256 校验失败"
  install -m 755 "$T/x/xray" /usr/local/bin/xray
  install -d -m 755 -o xray -g xray /usr/local/share/xray
  install -m 644 -o xray -g xray "$T/x/geoip.dat" /usr/local/share/xray/geoip.dat
  install -m 644 -o xray -g xray "$T/x/geosite.dat" /usr/local/share/xray/geosite.dat
  rm -rf "$T"; log "  已安装 xray $XRAY_VERSION（sha256 已校验）"; CHANGED=1
else log "  xray 已是钉死版本"; fi
if [ "$REALITY_ENABLE" = 1 ] || [ "$WS_BACKUP_MODE" != off ]; then
  step "3b/10 sing-box $SINGBOX_VERSION（REALITY 可选服务端 / WS 验证客户端）"
  if [ -x /usr/local/bin/sing-box ] && [ "$(sha256sum /usr/local/bin/sing-box | cut -d' ' -f1)" = "$SINGBOX_BIN_SHA256_AMD64" ]; then log "  sing-box 已是钉死版本"
  else
    T=$(mktemp -d)
    curl -fsSL --retry 3 -o "$T/sb.tgz" "$SINGBOX_URL_AMD64" || die "下载 sing-box 失败"
    [ "$(sha256sum "$T/sb.tgz" | cut -d' ' -f1)" = "$SINGBOX_TGZ_SHA256_AMD64" ] || die "sing-box tar.gz sha256 校验失败（版本钉死，拒绝安装）"
    tar -xzf "$T/sb.tgz" -C "$T"
    [ "$(sha256sum "$T"/sing-box-*/sing-box | cut -d' ' -f1)" = "$SINGBOX_BIN_SHA256_AMD64" ] || die "sing-box 二进制 sha256 校验失败"
    install -m 755 "$T"/sing-box-*/sing-box /usr/local/bin/sing-box
    rm -rf "$T"; log "  已安装 sing-box $SINGBOX_VERSION（sha256 已校验）"; CHANGED=1
  fi
fi
install -d -m 700 -o xray -g xray /var/log/xray
install -d -m 750 -o root -g xray /usr/local/etc/xray
install -d -m 755 /etc/xray /etc/xray/certs "$CERT_DIR"
install_file "$R/etc/logrotate.d/xray-edge" /etc/logrotate.d/xray-edge 644 || true
if install_file "$R/etc/systemd/system/xray.service" /etc/systemd/system/xray.service 644; then systemctl daemon-reload; fi
systemctl enable xray >/dev/null 2>&1

# ---------- 4. nftables（先放行新 SSH 端口，再谈关 22）----------
step "4/10 nftables 默认拒绝 (SSH $SSH_PORT$([ "$SSH_TRANSITION" = 1 ] && echo ' + 22 过渡'), 443/tcp, $HY2_PORT/udp${HOP_RANGE:+, 跳跃 $HOP_RANGE/udp→$HY2_PORT})"
nft -c -f "$R/etc/nftables.conf" || die "nftables 规则校验失败"
install_file "$R/etc/nftables.conf" /etc/nftables.conf 644 || true
nft -f /etc/nftables.conf
systemctl enable --now nftables >/dev/null 2>&1 || true  # 规则已由上一行加载；--now 让 unit 处于 active，verify 才通过

# ---------- --key-only：带安全闸地关闭密码登录 ----------
KEYONLY_DST=/etc/ssh/sshd_config.d/05-key-only.conf
KEYONLY_UNIT=skyline-relay-keyonly-revert
KEYONLY_MARK=skyline-relay-keyonly-test
keyonly_ssh() { # 本机新会话（参数追加给 ssh）
  ssh -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "$@" root@127.0.0.1 true 2>&1
}
keyonly_apply() {
  local src="$R/etc/ssh/sshd_config.d/05-key-only.conf" T rev prev tk
  T="$(sshd -T)"
  if [ -f "$KEYONLY_DST" ] && cmp -s "$src" "$KEYONLY_DST" && grep -q '^passwordauthentication no' <<<"$T" && grep -q '^kbdinteractiveauthentication no' <<<"$T"; then
    log "  key-only 已生效（无变化）"; return 0
  fi
  keyonly_guard || die "拒绝启用 --key-only：$AUTH_KEYS 不存在/为空/没有有效公钥（会把自己锁在门外）。先装好公钥并用密钥登录验证后再试"
  command -v systemd-run >/dev/null || die "--key-only 需要 systemd-run（自动回滚定时器）"
  command -v ssh >/dev/null && command -v ssh-keygen >/dev/null || { apt-get install -y -qq openssh-client >/dev/null || die "需要 openssh-client 做新会话验证"; }
  rev=/run/skyline-relay-keyonly-revert.sh; prev=/run/skyline-relay-keyonly.prev
  rm -f "$prev"; [ -f "$KEYONLY_DST" ] && cp -p "$KEYONLY_DST" "$prev"
  cat > "$rev" <<REV
#!/bin/bash
# skyline-relay --key-only 自动回滚：恢复原 drop-in（或删除）、移除临时测试公钥、重载 sshd
if [ -f "$prev" ]; then cp -p "$prev" "$KEYONLY_DST"; else rm -f "$KEYONLY_DST"; fi
if [ -f "$AUTH_KEYS" ]; then t=\$(mktemp); grep -v '$KEYONLY_MARK' "$AUTH_KEYS" > "\$t"; cat "\$t" > "$AUTH_KEYS"; rm -f "\$t"; fi
systemctl reload $SSH_UNIT
REV
  chmod 700 "$rev"
  systemctl stop "$KEYONLY_UNIT.timer" "$KEYONLY_UNIT.service" >/dev/null 2>&1 || true
  systemd-run --quiet --unit="$KEYONLY_UNIT" --on-active=180 /bin/bash "$rev" || die "无法创建自动回滚定时器，未改动 sshd"
  log "  已挂自动回滚定时器（180s 内未确认将恢复原 sshd 配置）"
  keyonly_fail() { /bin/bash "$rev" || true; systemctl stop "$KEYONLY_UNIT.timer" >/dev/null 2>&1 || true; rm -f "$rev" "$prev"; [ -n "${tk:-}" ] && rm -rf "$tk"; die "$1（已回滚 key-only，密码登录保持原状）"; }
  install_file "$src" "$KEYONLY_DST" 644 || true
  sshd -t || keyonly_fail "sshd -t 校验失败"
  systemctl reload "$SSH_UNIT" || keyonly_fail "sshd 重载失败"
  sleep 1
  T="$(sshd -T)"
  grep -q '^passwordauthentication no' <<<"$T" && grep -q '^kbdinteractiveauthentication no' <<<"$T" || keyonly_fail "sshd -T 显示密码登录仍开启（被更早的配置覆盖？）"
  tk=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -C "$KEYONLY_MARK" -f "$tk/k"
  [ -n "$(tail -c1 "$AUTH_KEYS")" ] && echo >> "$AUTH_KEYS"
  cat "$tk/k.pub" >> "$AUTH_KEYS"
  local out ok_key=0 pw_refused=0
  out=$(keyonly_ssh -i "$tk/k" -o IdentitiesOnly=yes) && ok_key=1
  out=$(keyonly_ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive) || true
  if grep -q 'Permission denied' <<<"$out" && ! grep -qE 'Permission denied \(.*(password|keyboard-interactive)' <<<"$out"; then pw_refused=1; fi
  grep -v "$KEYONLY_MARK" "$AUTH_KEYS" > "$tk/ak"; cat "$tk/ak" > "$AUTH_KEYS"; rm -rf "$tk"; tk=""
  [ "$ok_key" = 1 ] || keyonly_fail "新会话密钥登录失败"
  [ "$pw_refused" = 1 ] || keyonly_fail "密码登录没有被拒绝"
  systemctl stop "$KEYONLY_UNIT.timer" >/dev/null 2>&1 || true
  rm -f "$rev" "$prev"
  log "  key-only 已生效：新会话密钥登录成功、密码登录被拒；自动回滚定时器已取消"
}
keyonly_off() {
  [ -f "$KEYONLY_DST" ] || { log "  key-only 本就未启用"; return 0; }
  mkdir -p "$BACKUP_DIR/rootfs$(dirname "$KEYONLY_DST")"; cp -p "$KEYONLY_DST" "$BACKUP_DIR/rootfs$KEYONLY_DST"
  rm -f "$KEYONLY_DST"; CHANGED=1; sshd -t && systemctl reload "$SSH_UNIT"
  log "  已删除 $KEYONLY_DST：恢复密码登录"
}

# ---------- 5. sshd：先让新端口监听并确认，再决定关 22 ----------
step "5/10 sshd"
if [ "$SKIP_SSH" = 1 ]; then log "  --skip-ssh：不改 sshd"; else
  # Ubuntu 24.04 默认 ssh.socket 激活：Port 配置会被忽略，改回传统 ssh.service
  if systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active --quiet ssh.socket; then
    log "  停用 ssh.socket，改用 ssh.service（否则 Port 不生效）"
    systemctl disable --now ssh.socket >/dev/null 2>&1 || true
  fi
  SSH_UNIT=ssh; systemctl cat ssh.service >/dev/null 2>&1 || SSH_UNIT=sshd
  [ -d /etc/ssh/sshd_config.d ] || die "sshd 缺少 sshd_config.d（不支持的 OpenSSH 配置）"
  grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config || { cp -p /etc/ssh/sshd_config "$BACKUP_DIR.sshd_config" 2>/dev/null || true; sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config; }
  [ -f /etc/ssh/sshd_config.bak.edge ] || cp -p /etc/ssh/sshd_config /etc/ssh/sshd_config.bak.edge
  # Port 是累加的：主文件里写死的 Port 必须注释掉，否则 22 一直在（关 22 阶段才做）
  if [ "$SSH_TRANSITION" = 0 ]; then
    if grep -qE '^\s*Port\s' /etc/ssh/sshd_config; then
      sed -i -E 's/^(\s*Port\s.*)$/#\1  (moved to sshd_config.d\/10-edge-port.conf by skyline-relay)/' /etc/ssh/sshd_config; CHANGED=1
    fi
    for f in /etc/ssh/sshd_config.d/*.conf; do [ "$f" = /etc/ssh/sshd_config.d/10-edge-port.conf ] && continue; grep -qE '^\s*Port\s' "$f" 2>/dev/null && warn "  $f 里还有 Port 指令，可能让 sshd 继续监听其它端口"; done
  fi
  install_file "$R/etc/ssh/sshd_config.d/10-edge-port.conf" /etc/ssh/sshd_config.d/10-edge-port.conf 644 || true
  if [ "$SSH_HARDEN" = 1 ]; then install_file "$R/etc/ssh/sshd_config.d/20-edge-hardening.conf" /etc/ssh/sshd_config.d/20-edge-hardening.conf 644 || true
  else warn "  --no-ssh-hardening：不写 20-edge-hardening.conf"; fi
  mkdir -p /run/sshd  # sshd -t 需要特权分离目录（ssh.service 未启动时不存在）
  sshd -t || die "sshd 配置校验失败（已备份于 $BACKUP_DIR），请检查"
  # 主文件若显式 PubkeyAuthentication no 而 drop-in 未生效 → 改成 yes（不关密码登录）
  if [ "$(sshd -T | awk '$1=="pubkeyauthentication"{print $2}')" != yes ]; then
    sed -i -E 's/^(\s*PubkeyAuthentication\s+no.*)$/#\1  (skyline-relay)\nPubkeyAuthentication yes/' /etc/ssh/sshd_config
  fi
  sshd -t
  if [ "$SSH_HARDEN" = 1 ]; then  # drop-in 以“先到先得”生效：确认没有被别的文件抢先覆盖
    SSHD_T="$(sshd -T)"  # 先落变量：避免 pipefail + grep -q 提前退出的 SIGPIPE 误报
    for kv in "x11forwarding no" "maxauthtries 3" "logingracetime 30" "allowtcpforwarding no" "allowagentforwarding no"; do
      grep -qi "^$kv\$" <<<"$SSHD_T" || warn "  sshd -T 里 '$kv' 未生效（可能被更早的配置覆盖）"
    done
  fi
  systemctl enable "$SSH_UNIT" >/dev/null 2>&1
  systemctl reload-or-restart "$SSH_UNIT"
  for _ in 1 2 3 4 5 6 7 8 9 10; do ss -Hltn "sport = :$SSH_PORT" | grep -q . && break; sleep 1; done
  ss -Hltn "sport = :$SSH_PORT" | grep -q . || die "sshd 没有监听 $SSH_PORT！22 保持不变，请检查后重跑"
  log "  sshd 已监听 TCP $SSH_PORT"
  if [ "${KEY_ONLY:-0}" = 1 ]; then keyonly_apply; elif [ "$KEY_ONLY_OFF" = 1 ]; then keyonly_off; fi
  [ "$SSH_TRANSITION" = 0 ] && { SSH_CLOSED=1; save_state; log "  旧端口 22 已关闭（sshd 与 nftables 均不再放行；已建立的会话不受影响）"; }
fi
[ "$SSH_TRANSITION" = 1 ] && warn "SSH 仍同时监听 22 与 $SSH_PORT（过渡）。请在云厂商安全组放行 TCP $SSH_PORT，用新端口登录成功后，运行: ./deploy-edge.sh --close-ssh22"

# ---------- 6. Fail2ban ----------
step "6/10 Fail2ban"
install_file "$R/etc/fail2ban/jail.d/edge.local" /etc/fail2ban/jail.d/edge.local 644 || true
systemctl enable fail2ban >/dev/null 2>&1
systemctl restart fail2ban

# ---------- 7. WARP ----------
step "7/10 Cloudflare WARP $WARP_VERSION (local proxy 127.0.0.1:$WARP_SOCKS_PORT)"
if [ "$SKIP_WARP" = 1 ]; then warn "  --skip-warp：跳过"; else
  if [ "$(dpkg-query -W -f='${Version}' cloudflare-warp 2>/dev/null || true)" != "$WARP_VERSION" ]; then
    TK=$(mktemp); curl -fsSL --retry 3 https://pkg.cloudflareclient.com/pubkey.gpg -o "$TK" || die "下载 WARP 仓库公钥失败"
    gpg --dearmor < "$TK" > /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
    fpr=$(gpg --show-keys --with-colons /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg | awk -F: '$1=="fpr"{print $10; exit}')
    [ "$fpr" = "$WARP_REPO_KEY_FPR" ] || die "WARP 仓库公钥指纹不符: $fpr"
    rm -f "$TK"
    cn="$OS_CODENAME"; [ -n "$cn" ] || cn=$(lsb_release -cs)
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $cn main" > /etc/apt/sources.list.d/cloudflare-client.list
    apt-get update -qq
    apt-cache madison cloudflare-warp | awk '{print $3}' | grep -qx "$WARP_VERSION" \
      || die "WARP 仓库已不提供钉死版本 $WARP_VERSION（可用: $(apt-cache madison cloudflare-warp | awk '{print $3}' | head -3 | tr '\n' ' ')）。评估后更新 config/versions.env，或 --skip-warp"
    if [ "$OS_CODENAME" = noble ]; then
      got=$(apt-cache show "cloudflare-warp=$WARP_VERSION" | awk '/^SHA256:/{print $2; exit}')
      [ "$got" = "$WARP_DEB_SHA256_AMD64" ] || die "WARP deb sha256 与钉死值不符（$got）"
    fi
    apt-mark unhold cloudflare-warp >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --allow-downgrades "cloudflare-warp=$WARP_VERSION" >/dev/null
    apt-mark hold cloudflare-warp >/dev/null
    CHANGED=1
  else log "  cloudflare-warp 已是钉死版本"; fi
  systemctl enable --now warp-svc >/dev/null 2>&1
  for _ in $(seq 1 30); do warp-cli --accept-tos status >/dev/null 2>&1 && break; sleep 1; done
  W() { warp-cli --accept-tos "$@"; }
  W registration show >/dev/null 2>&1 || W registration new >/dev/null 2>&1 || W register >/dev/null 2>&1 || die "WARP 注册失败"
  if ! W settings 2>/dev/null | grep -q "WarpProxy on port $WARP_SOCKS_PORT"; then
    W mode proxy >/dev/null 2>&1 || W set-mode proxy >/dev/null
    W proxy port "$WARP_SOCKS_PORT" >/dev/null 2>&1 || W set-proxy-port "$WARP_SOCKS_PORT" >/dev/null
  fi
  W tunnel protocol set MASQUE >/dev/null 2>&1 || true
  W status 2>/dev/null | grep -q Connected || W connect >/dev/null 2>&1 || true
  ok=0; for _ in $(seq 1 45); do
    if curl -fsS --max-time 8 --proxy "socks5h://127.0.0.1:$WARP_SOCKS_PORT" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; then ok=1; break; fi; sleep 2; done
  [ "$ok" = 1 ] && log "  WARP 通过 127.0.0.1:$WARP_SOCKS_PORT 出口，trace warp=on" || die "WARP 未能连通（trace 没有 warp=on）。检查出站网络 / 防火墙"
  install_file "$R/usr/local/sbin/warp-watchdog.sh" /usr/local/sbin/warp-watchdog.sh 700 || true
  for u in warp-watchdog.service warp-watchdog.timer; do install_file "$R/etc/systemd/system/$u" "/etc/systemd/system/$u" 644 || true; done
  systemctl daemon-reload; systemctl enable --now warp-watchdog.timer >/dev/null 2>&1
fi

# ---------- 8. 证书 ----------
step "8/10 TLS 证书 ($DOMAIN)"
install -m 700 -d "$EDGE_DIR"
install_file "$R/root/edge/cert-reload.sh" "$EDGE_DIR/cert-reload.sh" 700 || true
install_file "$R/root/edge/renew-cert.sh"  "$EDGE_DIR/renew-cert.sh" 755 || true
CERT_OK=0
if [ -s "$CERT_DIR/fullchain.pem" ] && [ -s "$CERT_DIR/key.pem" ] && openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkend $((30*86400)) >/dev/null 2>&1 \
   && openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -ext subjectAltName 2>/dev/null | grep -q "DNS:$DOMAIN"; then
  if [ "$SKIP_CERT" = 1 ] || [ ! -e "$CERT_DIR/SELF_SIGNED" ]; then CERT_OK=1; log "  已有有效证书（>30 天），跳过签发"; fi
fi
if [ "$CERT_OK" = 0 ]; then
  if [ "$SKIP_CERT" = 1 ]; then
    warn "  --skip-cert：生成自签名证书（客户端 insecure=0 将无法验证！仅用于测试）"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 -subj "/CN=$DOMAIN" -addext "subjectAltName=DNS:$DOMAIN" \
      -keyout "$CERT_DIR/key.pem" -out "$CERT_DIR/fullchain.pem" 2>/dev/null
    touch "$CERT_DIR/SELF_SIGNED"; "$EDGE_DIR/cert-reload.sh" || true
  else
    # DNS 必须指向本机
    resolved=$(getent ahostsv4 "$DOMAIN" | awk '{print $1; exit}' || true)
    [ "$resolved" = "$SERVER_IP" ] || die "域名 $DOMAIN 解析为 '${resolved:-空}'，不是 $SERVER_IP；请先修正 DNS（sslip.io 域名应自动解析）"
    # 443/tcp 必须空闲（tls-alpn-01 standalone）
    if ss -Hltn 'sport = :443' | grep -q .; then
      if [ "${WITH_SUB:-0}" = 1 ] && systemctl is-active --quiet edge-sub; then systemctl stop edge-sub; SUB_RESTART=1
      elif systemctl is-active --quiet sb-reality 2>/dev/null; then systemctl stop sb-reality; REALITY_RESTART=1
      else die "TCP 443 已被占用，tls-alpn-01 无法签发"; fi
    fi
    if [ ! -x /root/.acme.sh/acme.sh ]; then
      T=$(mktemp -d); curl -fsSL --retry 3 -o "$T/a.tgz" "$ACME_URL" || die "下载 acme.sh 失败"
      tar -xzf "$T/a.tgz" -C "$T"; ad=$(find "$T" -maxdepth 1 -type d -name 'acme.sh-*' | head -1)
      [ "$(sha256sum "$ad/acme.sh" | cut -d' ' -f1)" = "$ACME_SCRIPT_SHA256" ] || die "acme.sh sha256 校验失败（版本钉死）"
      ( cd "$ad" && ./acme.sh --install --home /root/.acme.sh --accountemail "$ACME_EMAIL" --nocron --no-profile >/dev/null 2>&1 ) || die "acme.sh 安装失败"
      rm -rf "$T"
    fi
    AC=/root/.acme.sh/acme.sh
    $AC --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    $AC --issue -d "$DOMAIN" --alpn --keylength ec-256 --server letsencrypt --accountemail "$ACME_EMAIL" \
      || { rc=$?; [ $rc -eq 2 ] || die "证书签发失败 (acme.sh rc=$rc)。常见原因: 安全组/防火墙未放行 TCP 443、域名解析不对、LE 限频"; }
    $AC --install-cert -d "$DOMAIN" --ecc --fullchain-file "$CERT_DIR/fullchain.pem" --key-file "$CERT_DIR/key.pem" --reloadcmd "$EDGE_DIR/cert-reload.sh"
    rm -f "$CERT_DIR/SELF_SIGNED"
    [ "${SUB_RESTART:-0}" = 1 ] && systemctl start edge-sub || true
    [ "${REALITY_RESTART:-0}" = 1 ] && systemctl start sb-reality || true
  fi
  CHANGED=1
fi
chgrp xray "$CERT_DIR/key.pem"; chmod 640 "$CERT_DIR/key.pem"; chmod 755 /etc/xray /etc/xray/certs "$CERT_DIR"
# 续期 cron（root crontab，幂等）
if [ "$SKIP_CERT" = 0 ]; then
  CRON_LINE="$(cert_renew_cron_line "$EDGE_DIR")"   # 每天一次，CERT_RENEW_AT（默认北京时间 04:07，低峰）
  ( crontab -l 2>/dev/null | grep -vF "renew-cert.sh" || true; echo "$CRON_LINE" ) | crontab -
fi
# 证书续期失败告警：每天检查一次，剩余 < $CERT_ALERT_DAYS 天 → journald err 级别 + /var/lib/edge/cert-check.status
install_file "$R/usr/local/sbin/edge-cert-check.sh" /usr/local/sbin/edge-cert-check.sh 700 || true
for u in edge-cert-check.service edge-cert-check.timer; do install_file "$R/etc/systemd/system/$u" "/etc/systemd/system/$u" 644 || true; done
systemctl daemon-reload; systemctl enable --now edge-cert-check.timer >/dev/null 2>&1
/usr/local/sbin/edge-cert-check.sh || warn "  edge-cert-check: 证书状态告警（见 journalctl -t edge-cert-check）"

# ---------- 9. Xray 配置 → 测试 → 重启 ----------
step "9/10 Xray 配置"
chown root:xray "$CERT_DIR/key.pem"
T=$(mktemp --suffix=.json); cp "$R/usr/local/etc/xray/config.json" "$T"
xray run -test -config "$T" >/dev/null 2>&1 || { xray run -test -config "$T" || true; die "xray -test 失败，未改动线上配置"; }
chown -R xray:xray /var/log/xray  # xray -test 以 root 运行会创建 root 属主的日志文件，服务(User=xray)随后无法写入
if install_file "$T" /usr/local/etc/xray/config.json 640 root:xray; then XRAY_CHANGED=1; else XRAY_CHANGED=0; fi
rm -f "$T"
if [ "$XRAY_CHANGED" = 1 ] || ! systemctl is-active --quiet xray; then
  systemctl restart xray; sleep 2
  if ! systemctl is-active --quiet xray; then
    prev="$BACKUP_DIR/rootfs/usr/local/etc/xray/config.json"
    if [ -f "$prev" ]; then install -m 640 -o root -g xray "$prev" /usr/local/etc/xray/config.json; systemctl restart xray; die "xray 启动失败，已回滚到上一个配置"; fi
    journalctl -u xray -n 20 --no-pager >&2; die "xray 启动失败"
  fi
fi
log "  xray 运行中"

# HY2 + Salamander 冷备（独立服务 xray-salamander；SALAMANDER_ENABLE=0 时只装配置/单元，不启动，nft 也不放行）
if [ -n "$SALAMANDER_PORT" ]; then
  T=$(mktemp --suffix=.json); cp "$R/usr/local/etc/xray/salamander.json" "$T"
  xray run -test -config "$T" >/dev/null 2>&1 || { xray run -test -config "$T" || true; rm -f "$T"; die "xray -test (salamander.json) 失败"; }
  chown -R xray:xray /var/log/xray
  if install_file "$T" /usr/local/etc/xray/salamander.json 640 root:xray; then SA_CHANGED=1; else SA_CHANGED=0; fi
  rm -f "$T"
  if install_file "$R/etc/systemd/system/xray-salamander.service" /etc/systemd/system/xray-salamander.service 644; then systemctl daemon-reload; SA_CHANGED=1; fi
  if [ "$SALAMANDER_ENABLE" = 1 ]; then
    systemctl enable xray-salamander >/dev/null 2>&1
    if [ "$SA_CHANGED" = 1 ] || ! systemctl is-active --quiet xray-salamander; then systemctl restart xray-salamander; sleep 2; fi
    systemctl is-active --quiet xray-salamander || { journalctl -u xray-salamander -n 20 --no-pager >&2; die "xray-salamander 启动失败（主 HY2 不受影响）"; }
    log "  Salamander 冷备已启用: UDP $SALAMANDER_PORT"
  else
    systemctl disable --now xray-salamander >/dev/null 2>&1 || true
    log "  Salamander 冷备已准备（未启用；启用: $EDGE_DIR/kit/tools/salamander.sh --enable）"
  fi
elif [ -e /etc/systemd/system/xray-salamander.service ]; then
  systemctl disable --now xray-salamander >/dev/null 2>&1 || true
  for f in usr/local/etc/xray/salamander.json etc/systemd/system/xray-salamander.service; do [ -e "/$f" ] && { mkdir -p "$BACKUP_DIR/rootfs/$(dirname "$f")"; cp -a "/$f" "$BACKUP_DIR/rootfs/$f"; rm -f "/$f"; }; done
  systemctl daemon-reload; log "  已移除 Salamander 冷备（SALAMANDER_PORT 为空）"; CHANGED=1
fi

# 每晚回程监测（ROUTE_MONITOR）
if [ "$ROUTE_MONITOR" = 1 ]; then
  nexttrace_install
  install_file "$R/usr/local/sbin/edge-route-monitor.sh" /usr/local/sbin/edge-route-monitor.sh 700 || true
  for u in edge-route-monitor.service edge-route-monitor.timer; do install_file "$R/etc/systemd/system/$u" "/etc/systemd/system/$u" 644 || true; done
  install -d -m 700 "$EDGE_DIR/monitor"
  systemctl daemon-reload; systemctl enable --now edge-route-monitor.timer >/dev/null 2>&1
  log "  回程监测已启用（$MONITOR_CALENDAR；日志 $EDGE_DIR/monitor，保留 $MONITOR_KEEP_DAYS 天）"
elif [ -e /etc/systemd/system/edge-route-monitor.timer ]; then
  systemctl disable --now edge-route-monitor.timer >/dev/null 2>&1 || true
  for f in usr/local/sbin/edge-route-monitor.sh etc/systemd/system/edge-route-monitor.service etc/systemd/system/edge-route-monitor.timer; do [ -e "/$f" ] && { mkdir -p "$BACKUP_DIR/rootfs/$(dirname "$f")"; cp -a "/$f" "$BACKUP_DIR/rootfs/$f"; rm -f "/$f"; }; done
  systemctl daemon-reload; log "  已关闭回程监测（日志保留在 $EDGE_DIR/monitor）"; CHANGED=1
fi

# 访问日志关闭(隐私)：清掉已有访问日志（覆写后删除轮转副本）
if [ "$ACCESS_LOG" = off ]; then
  for f in /var/log/xray/access.log /var/log/xray/access-reality.log; do [ -s "$f" ] && { shred -n1 -z "$f" 2>/dev/null || true; : > "$f"; log "  已清空 $f（访问日志已关闭）"; }; done
  for f in /var/log/xray/access.log.* /var/log/xray/access-reality.log.*; do [ -e "$f" ] && { shred -u "$f" 2>/dev/null || rm -f "$f"; log "  已销毁 $f"; }; done
fi

# 显式 --no-subscription：停掉并禁用 edge-sub（释放 TCP 443，REALITY 需要）
if [ "${NO_SUB:-0}" = 1 ] && systemctl is-enabled edge-sub >/dev/null 2>&1; then systemctl disable --now edge-sub >/dev/null 2>&1; log "  已停用订阅端点 edge-sub（--no-subscription）"; CHANGED=1; fi

# ---------- 9b. REALITY 实例 (TCP 443, 附加节点；sing-box 服务端) ----------
# 迁移：旧版工具包用 xray@reality 做 REALITY 服务端。Xray 的 REALITY 服务端会拒绝 sing-box 客户端，所以现在统一用 sing-box，
# xray@reality 必须保持 masked（不能再被启动），旧的 xray reality.json（含私钥）与 xray@.service 模板一并清掉。
if [ "$REALITY_ENABLE" = 1 ]; then
  step "9b REALITY (sb-reality = sing-box, TCP $REALITY_PORT)"
  # 先确认伪装目标可达且支持 TLS1.3 + h2（否则 REALITY 握手回源会失败，且是被探测的特征）
  [ "${REALITY_SKIP_DEST_CHECK:-0}" = 1 ] || curl -fsS -o /dev/null --max-time 10 --tlsv1.3 --http2 "https://$REALITY_DEST/" || die "REALITY 目标 $REALITY_DEST 不可达 / 不支持 TLS1.3+h2，换一个 --reality-dest"
  install -d -m 750 -o root -g xray /etc/sing-box-reality
  T=$(mktemp --suffix=.json); cp "$R/etc/sing-box-reality/config.json" "$T"
  sing-box check -c "$T" >/dev/null 2>&1 || { sing-box check -c "$T" || true; rm -f "$T"; die "sing-box check (REALITY) 失败，未改动线上"; }
  if install_file "$R/etc/systemd/system/sb-reality.service" /etc/systemd/system/sb-reality.service 644; then systemctl daemon-reload; fi
  if install_file "$T" /etc/sing-box-reality/config.json 640 root:xray; then RE_CHANGED=1; else RE_CHANGED=0; fi
  rm -f "$T"
  # 旧 xray@reality：停掉并 mask（先于 sb-reality 启动，释放 TCP 443）
  if systemctl is-active --quiet xray@reality 2>/dev/null; then RE_CHANGED=1; fi
  systemctl disable --now xray@reality >/dev/null 2>&1 || systemctl stop xray@reality >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/xray@.service   # 旧版的实例模板（不再使用）
  systemctl mask xray@reality >/dev/null 2>&1 || true
  if [ -f /usr/local/etc/xray/reality.json ]; then shred -u /usr/local/etc/xray/reality.json 2>/dev/null || rm -f /usr/local/etc/xray/reality.json; log "  已销毁旧 xray reality.json（含私钥；REALITY 现由 sing-box 提供）"; CHANGED=1; fi
  systemctl daemon-reload
  systemctl enable sb-reality >/dev/null 2>&1
  if [ "$RE_CHANGED" = 1 ] || ! systemctl is-active --quiet sb-reality; then
    systemctl stop sb-reality 2>/dev/null || true
    ss -Hltn "sport = :$REALITY_PORT" | grep -q . && die "TCP $REALITY_PORT 已被占用，REALITY 无法启动（edge-sub?）"
    systemctl restart sb-reality; sleep 2
    systemctl is-active --quiet sb-reality || { journalctl -u sb-reality -n 20 --no-pager >&2; die "sb-reality 启动失败（HY2 不受影响）"; }
  fi
  ss -Hltnp "sport = :$REALITY_PORT" | grep -q sing-box && log "  REALITY(sing-box) 监听 TCP $REALITY_PORT，dest=$REALITY_DEST" || die "sb-reality 没有监听 TCP $REALITY_PORT"
elif systemctl is-active --quiet sb-reality 2>/dev/null; then warn "  sb-reality 正在运行但这次没带 --with-reality；保持不变（REALITY_ENABLE 已在 state 中记录则不会出现此提示）"; fi

# ---------- 10. 辅助脚本 / 订阅 ----------
step "10/10 辅助脚本与订阅"
# 从别处（如 /root/skyline-relay）部署时，先清掉旧的 kit 副本，避免残留旧版文件
[ "$(readlink -f "$KIT_DIR")" = "$(readlink -f "$EDGE_DIR/kit")" ] || rm -rf "$EDGE_DIR/kit"
mkdir -p "$EDGE_DIR/kit"
tar -C "$KIT_DIR" --exclude=./.git --exclude=./out --exclude=./rootfs -cf - . | tar -C "$EDGE_DIR/kit" --no-same-owner -xf -
chmod 700 "$EDGE_DIR/kit"
ln -sf "$EDGE_DIR/kit/tools/set-static-socks.sh" "$EDGE_DIR/set-static-socks.sh"
ln -sf "$EDGE_DIR/kit/tools/drop-fallback.sh" "$EDGE_DIR/drop-fallback.sh"
ln -sf "$EDGE_DIR/kit/verify-edge.sh" "$EDGE_DIR/verify-edge.sh"
ln -sf "$EDGE_DIR/kit/gen-clients.sh" "$EDGE_DIR/gen-clients.sh"
if [ "${WITH_SUB:-0}" = 1 ]; then
  install -d -m 750 -o root -g xray "$SUB_ROOT"
  printf 'EDGE_SUB_TOKEN=%s\n' "$SUB_TOKEN" > "$EDGE_DIR/sub.env"; chmod 600 "$EDGE_DIR/sub.env"
  install_file "$R/usr/local/lib/edge-sub/server.py" /usr/local/lib/edge-sub/server.py 755 || true
  install_file "$R/etc/systemd/system/edge-sub.service" /etc/systemd/system/edge-sub.service 644 || true
  systemctl daemon-reload
  "$KIT_DIR/gen-clients.sh" --publish "$SUB_ROOT" --quiet
  chown -R root:xray "$SUB_ROOT"; chmod 750 "$SUB_ROOT"; chmod 640 "$SUB_ROOT"/*
  systemctl enable edge-sub >/dev/null 2>&1; systemctl restart edge-sub
  for _ in $(seq 1 15); do ss -Hltn 'sport = :443' | grep -q . && break; sleep 1; done
  ss -Hltn 'sport = :443' | grep -q . || { journalctl -u edge-sub -n 10 --no-pager >&2; die "edge-sub 没有监听 TCP 443"; }
  log "  订阅端点已启用（TCP 443）。订阅 URL（保密！）:"
  log "    https://$DOMAIN/$SUB_TOKEN/openclash.yaml   (OpenClash)"
  log "    https://$DOMAIN/$SUB_TOKEN/singbox.json     (NetProxy: sub add <名称> <URL>)"
  log "    https://$DOMAIN/$SUB_TOKEN/hy2.b64          (v2rayN 等)"
else
  if systemctl is-enabled edge-sub >/dev/null 2>&1; then warn "  订阅端点之前已启用但这次没带 --with-subscription；保持不变"; fi
fi
oom_live_apply   # 已在运行的 xray/sb-reality 立即套用 unit 里的 OOMScoreAdjust（不重启）
save_state

# ---------- 验证 ----------
step "验证"
vargs=(--local); [ "$SKIP_WARP" = 1 ] && vargs+=(--skip-warp); [ "$SKIP_CERT" = 1 ] && vargs+=(--skip-cert)
rc=0; "$KIT_DIR/verify-edge.sh" "${vargs[@]}" || rc=$?
echo >&2
log "SERVER_IP=$SERVER_IP DOMAIN=$DOMAIN HY2_PORT=$HY2_PORT/udp SSH_PORT=$SSH_PORT/tcp"
REALITY_PORT_NOTE=""; [ "$REALITY_ENABLE" = 1 ] && [ "$REALITY_PORT" != 443 ] && REALITY_PORT_NOTE=", TCP $REALITY_PORT(REALITY)"
log "云厂商安全组 / 面板防火墙务必放行: TCP $SSH_PORT, TCP 443${REALITY_PORT_NOTE:-}, UDP $HY2_PORT${FALLBACK_PORT:+, UDP $FALLBACK_PORT}${EXTRA_TCP_PORTS:+, 额外 TCP $EXTRA_TCP_PORTS}${EXTRA_UDP_PORTS:+, 额外 UDP $EXTRA_UDP_PORTS}"
# 新增备用与既有栈独立；升级不因缺少新字段而新增/重启任何备用。
if [ "$WS_BACKUP_MODE" != off ]; then
  if [ -e /etc/systemd/system/skyline-ws.service ]; then
    log "WS 备用已存在：不重装、不重启；生成订阅时重新核对就绪状态"
  elif ! "$KIT_DIR/tools/ws-backup.sh" --mode "$WS_BACKUP_MODE" ${WS_HOSTNAME:+--hostname "$WS_HOSTNAME"}; then
    warn "WS 备用未就绪；HY2 保留，不能宣称备用已验收"; rc=1
  fi
fi

# 首次发布早于独立备用验收；在最终地址确认后刷新文件，不重启订阅服务。
if [ "$WS_BACKUP_MODE" != off ] && [ "${WITH_SUB:-0}" = 1 ]; then
  if "$KIT_DIR/gen-clients.sh" --publish "$SUB_ROOT" --quiet; then
    chown -R root:xray "$SUB_ROOT"; chmod 750 "$SUB_ROOT"; chmod 640 "$SUB_ROOT"/*
  else
    warn "WS 后的订阅文件刷新失败；不得宣称端点已包含备用"; rc=1
  fi
fi

# 自动生成客户端文件（OpenClash yaml / NetProxy sing-box json / hy2 分享链接 / base64；含密码，目录 700、文件 600，不要提交）
install -d -m 700 "$EDGE_DIR/clients"
if "$KIT_DIR/gen-clients.sh" --out "$EDGE_DIR/clients" --quiet >"$EDGE_DIR/clients.log" 2>&1; then
  chmod 600 "$EDGE_DIR"/clients/* "$EDGE_DIR/clients.log" 2>/dev/null || true
  log "客户端文件已生成: $EDGE_DIR/clients/ （$(ls "$EDGE_DIR/clients" | tr '\n' ' ')；REALITY 节点端口 $REALITY_PORT；含密码，权限 600）"
else cat "$EDGE_DIR/clients.log" >&2; warn "gen-clients.sh 失败（见上）；可手动运行 $EDGE_DIR/gen-clients.sh --out $EDGE_DIR/clients"; rc=1; fi
log "之后改了任何端口/选项，客户端必须重新导入新生成的订阅/配置（旧节点端口不会自动更新）"
log "本次是否有改动: $([ "$CHANGED" = 1 ] && echo 是 || echo 否（幂等，已是目标状态）)；备份目录: $BACKUP_DIR"
[ $rc -eq 0 ] && log "部署完成，全部检查通过。" || { warn "部署完成，但有检查未通过（见上）"; exit 1; }
