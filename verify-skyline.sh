#!/usr/bin/env bash
# skyline-relay 校验 / 漂移检查：把「线上实际文件」与「工具包按参数渲染出的期望文件」逐个对比，并检查服务状态。
#   在服务器上:   ./verify-skyline.sh --local
#   从你的机器:   ./verify-skyline.sh --host <ssh 别名>     （只用 ssh；把工具包 tar 过去在远端跑 --local，不碰别的端口）
# 参数来源: /root/skyline/state.env + secrets；若不存在(例如不是用本工具包部署的老机器)加 --infer 从线上文件反推。
# 退出码: 0 全部通过 / 1 有失败项。
set -uo pipefail
HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
cd "$HERE" || exit 1
# shellcheck source=lib/common.sh
. ./lib/common.sh

MODE=local; HOST=""; SKIP_WARP=0; SKIP_CERT=0; INFER=0; FAILCLOSED=0
while [ $# -gt 0 ]; do
  case "$1" in
    --local) MODE=local; shift;;
    --host) MODE=remote; HOST="$2"; shift 2;;
    --skip-warp) SKIP_WARP=1; shift;;
    --skip-cert) SKIP_CERT=1; shift;;
    --infer) INFER=1; shift;;
    --fail-closed-test) FAILCLOSED=1; shift;;
    -h|--help) sed -n '2,9p' "$0"; exit 0;;
    *) echo "未知参数 $1" >&2; exit 2;;
  esac
done

if [ "$MODE" = remote ]; then
  args=(--local); [ $SKIP_WARP = 1 ] && args+=(--skip-warp); [ $SKIP_CERT = 1 ] && args+=(--skip-cert); [ $INFER = 1 ] && args+=(--infer); [ $FAILCLOSED = 1 ] && args+=(--fail-closed-test)
  printf -v qargs '%q ' "${args[@]}"
  tar -C "$HERE" --exclude=./.git --exclude=./out --exclude=./rootfs -cf - . \
    | ssh -o BatchMode=yes "$HOST" "d=\$(mktemp -d) && tar -C \"\$d\" -xf - && bash \"\$d/verify-skyline.sh\" $qargs; rc=\$?; rm -rf \"\$d\"; exit \$rc"
  exit $?
fi

[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 2; }
PASS=0; FAIL=0; WARN=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m  %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$*"; }
wrn()  { WARN=$((WARN+1)); printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
chk()  { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
# WARP 路由的期望域名清单：AI（总是）+ Google 全家（GOOGLE_VIA_WARP=1 时）
warp_domains_expected() { domains_list "$HERE/config/ai-domains.txt"; [ "${GOOGLE_VIA_WARP:-0}" = 1 ] && domains_list "$HERE/config/google-domains.txt"; true; }
# GOOGLE_VIA_WARP=1 时的端到端：经客户端代理访问 Google 必须不被判成大陆（不跳 google.com.hk / hkredirect），Play/Gemini 接口可达
# $1=标签 $2=curl 代理参数
google_e2e() {
  local label="$1" rp="$2" r code loc
  r=$(curl -sS -o /dev/null --max-time 15 $rp -w '%{http_code} %{redirect_url}' https://www.google.com/ 2>/dev/null || true)
  code=${r%% *}; loc=${r#* }
  if [ -z "$code" ] || [ "$code" = 000 ]; then bad "$label: www.google.com 经 WARP 不可达（WARP 挂了 = fail-closed？）"
  elif grep -qiE 'google\.com\.hk|hkredirect|google\.cn' <<<"$loc"; then bad "$label: www.google.com 跳到 $(cut -d'?' -f1 <<<"$loc")（仍被判成大陆 → Google 没走 WARP）"
  else ok "$label: www.google.com 未跳 google.com.hk（HTTP $code，Google 出口=WARP）"; fi
  code=$(curl -sS -o /dev/null --max-time 15 $rp -w '%{http_code}' https://connectivitycheck.gstatic.com/generate_204 2>/dev/null || true)
  [ "$code" = 204 ] && ok "$label: connectivitycheck.gstatic.com 204（Play/Android 连通性接口可达）" || bad "$label: connectivitycheck.gstatic.com 返回 '${code:-无}'"
  code=$(curl -sS -o /dev/null --max-time 15 $rp -w '%{http_code}' https://gemini.google.com/ 2>/dev/null || true)
  case "$code" in 2??|3??) ok "$label: gemini.google.com HTTP $code";; *) bad "$label: gemini.google.com 返回 '${code:-无}'";; esac
}

# ---------- 参数 ----------
load_state
[ "$FAILCLOSED" = 0 ] || require_managed_install
if [ $INFER = 1 ] || [ -z "${SSH_PORT:-}" ] || [ -z "${HY2_PASSWORD:-}" ]; then
  C=/usr/local/etc/xray/config.json
  [ -r "$C" ] || { echo "没有 state.env 也没有 $C，无法推断参数；请先部署或手动传环境变量" >&2; exit 2; }
  : "${SSH_PORT:=$(sshd -T | awk '$1=="port"{p=$2} END{print p}' | head -1)}"
  # 过渡态可能同时监听 22: 取非 22 的那个
  sp=$(sshd -T | awk '$1=="port" && $2!=22{print $2; exit}'); [ -n "$sp" ] && SSH_PORT="$sp"
  : "${HY2_PORT:=$(jq -r '.inbounds[]|select(.tag=="hy2-xr")|.port' "$C")}"
  : "${HY2_PASSWORD:=$(jq -r '.inbounds[]|select(.tag=="hy2-xr")|.settings.users[0].auth' "$C")}"
  : "${FALLBACK_PORT:=$(jq -r '.inbounds[]|select(.tag=="hy2-xr-tmp")|.port // empty' "$C")}"
  : "${DOMAIN:=$(jq -r '.inbounds[]|select(.tag=="hy2-xr")|.streamSettings.tlsSettings.certificates[0].certificateFile' "$C" | awk -F/ '{print $(NF-1)}')}"
  so=$(jq -r '.outbounds[]|select(.tag=="static-socks")|.settings|"\(.address) \(.port) \(.user // "") \(.pass // "")"' "$C" 2>/dev/null | head -1)
  if [ -n "$so" ]; then read -r STATIC_SOCKS_HOST STATIC_SOCKS_PORT STATIC_SOCKS_USER STATIC_SOCKS_PASS <<<"$so"; fi
  [ -n "${SERVER_IP:-}" ] || SERVER_IP=$(detect_server_ip || echo 0.0.0.0)
  # 新功能的线上状态反推（老机器没有 state.env 时）
  if [ -z "${ACCESS_LOG:-}" ]; then [ "$(jq -r '.log.access // ""' "$C")" = none ] && ACCESS_LOG=off || ACCESS_LOG=on; fi
  if [ -z "${MASQ_MODE:-}" ]; then
    mt=$(jq -r '.inbounds[0].streamSettings.hysteriaSettings.masquerade.type // "none"' "$C")
    case "$mt" in proxy) MASQ_MODE=proxy; MASQ_URL=$(jq -r '.inbounds[0].streamSettings.hysteriaSettings.masquerade.url' "$C");; string) MASQ_MODE=string;; *) MASQ_MODE=none;; esac
  fi
  if [ -z "${HOP_RANGE:-}" ] && [ -r /etc/nftables.conf ]; then HOP_RANGE=$(sed -nE 's/^[[:space:]]*udp dport ([0-9]+-[0-9]+) counter redirect to :[0-9]+.*/\1/p' /etc/nftables.conf | head -1); fi
  RJ=/etc/sing-box-reality/config.json   # REALITY 由 sing-box 提供（旧版 xray reality.json 已弃用）
  if [ -z "${REALITY_ENABLE:-}" ] && [ -r "$RJ" ]; then
    REALITY_ENABLE=1
    REALITY_UUID=$(jq -r '.inbounds[0].users[0].uuid' "$RJ"); REALITY_PRIVATE_KEY=$(jq -r '.inbounds[0].tls.reality.private_key' "$RJ")
    REALITY_SHORT_ID=$(jq -r '.inbounds[0].tls.reality.short_id[0]' "$RJ"); REALITY_DEST=$(jq -r '.inbounds[0].tls.server_name' "$RJ"); REALITY_PORT=$(jq -r '.inbounds[0].listen_port // 443' "$RJ")
    REALITY_PUBLIC_KEY=$(xray x25519 -i "$REALITY_PRIVATE_KEY" 2>/dev/null | awk -F': *' 'tolower($1) ~ /(public|password)/ {print $2}' | tr -d '[:space:]')
  fi
  if [ -z "${AI_IP_RULES:-}" ]; then
    ipj=$(jq -c '[.routing.rules[]|select(.outboundTag=="warp-official" and .network=="tcp" and has("ip"))|.ip[]]' "$C")
    if [ "$ipj" != "[]" ]; then AI_IP_RULES=1; AI_IPS_FILE=$(mktemp); jq -r '.[]' <<<"$ipj" > "$AI_IPS_FILE"; fi
  fi
  if [ -z "${GOOGLE_VIA_WARP:-}" ]; then
    jq -e '[.routing.rules[]|select(.outboundTag=="warp-official" and has("domain"))|.domain[]]|index("domain:googleapis.com")' "$C" >/dev/null 2>&1 && GOOGLE_VIA_WARP=1 || GOOGLE_VIA_WARP=0
  fi
  if [ -z "${STREAM_TUNE:-}" ]; then jq -e '.policy.levels["0"].connIdle == 1800' "$C" >/dev/null 2>&1 && STREAM_TUNE=1 || STREAM_TUNE=0; fi
  if [ -z "${RITHMIC_PIN:-}" ]; then jq -e '[.routing.rules[]|select(.outboundTag=="direct")|(.domain // [])[]]|index("domain:rithmic.com")' "$C" >/dev/null 2>&1 && RITHMIC_PIN=1 || RITHMIC_PIN=0; fi
  if [ -z "${TCP_TUNE:-}" ]; then [ -e /etc/sysctl.d/99-skyline-tcp.conf ] && TCP_TUNE=1 || TCP_TUNE=0; fi
  [ -d /etc/apt/apt.conf.d ] && { [ -e /etc/apt/apt.conf.d/52skyline-unattended ] && AUTO_UPDATES=1 || AUTO_UPDATES=0; }
  if [ -z "${FQ_FLOW_LIMIT:-}" ] && [ -r /usr/local/sbin/skyline-fq-tune.sh ]; then FQ_FLOW_LIMIT=$(sed -nE 's/^LIMIT=([0-9]+).*/\1/p' /usr/local/sbin/skyline-fq-tune.sh | head -1); fi
  if [ -z "${JOURNAL_MAX:-}" ] && [ -r /etc/systemd/journald.conf.d/50-skyline.conf ]; then JOURNAL_MAX=$(sed -nE 's/^SystemMaxUse=(.*)/\1/p' /etc/systemd/journald.conf.d/50-skyline.conf); fi
  if [ -z "${SWAP_MB:-}" ] && [ -e /swapfile-skyline ]; then SWAP_MB=$(( $(stat -c %s /swapfile-skyline) / 1048576 )); fi
  SJ=/usr/local/etc/xray/salamander.json
  if [ -z "${SALAMANDER_PORT:-}" ] && [ -r "$SJ" ]; then
    SALAMANDER_PORT=$(jq -r '.inbounds[0].port' "$SJ"); SALAMANDER_PASSWORD=$(jq -r '.inbounds[0].streamSettings.finalmask.udp[0].settings.password' "$SJ")
    systemctl is-enabled --quiet xray-salamander 2>/dev/null && SALAMANDER_ENABLE=1 || SALAMANDER_ENABLE=0
  fi
  if [ -z "${ROUTE_MONITOR:-}" ] && [ -r /usr/local/sbin/skyline-route-monitor.sh ]; then
    ROUTE_MONITOR=1; MONITOR_TARGETS=$(sed -nE 's/^TARGETS="([^"]*)".*/\1/p' /usr/local/sbin/skyline-route-monitor.sh | tr ' ' ','); MONITOR_KEEP_DAYS=$(sed -nE 's/^KEEP=([0-9]+).*/\1/p' /usr/local/sbin/skyline-route-monitor.sh)
    MONITOR_CALENDAR=$(sed -nE 's/^OnCalendar=(.*)/\1/p' /etc/systemd/system/skyline-route-monitor.timer 2>/dev/null)
    grep -q -- '-d disable-geoip' /usr/local/sbin/skyline-route-monitor.sh && MONITOR_GEOIP=0
    MONITOR_RANDOM_DELAY=$(sed -nE 's/^RandomizedDelaySec=([0-9]+).*/\1/p' /etc/systemd/system/skyline-route-monitor.timer 2>/dev/null); : "${MONITOR_RANDOM_DELAY:=0}"
  fi
fi
resolve_params
# SSH 是否仍在过渡（同时放行 22）：看线上 nftables 里有没有 22
SSH_TRANSITION=0
grep -q 'dport 22 ' /etc/nftables.conf 2>/dev/null && SSH_TRANSITION=1
export SSH_TRANSITION

echo "== skyline-relay verify  (DOMAIN=$DOMAIN SSH_PORT=$SSH_PORT HY2_PORT=$HY2_PORT 备用端口=${FALLBACK_PORT:-无}$([ "$REALITY_ENABLE" = 1 ] && echo " REALITY=TCP $REALITY_PORT")${EXTRA_TCP_PORTS:+ 额外TCP=$EXTRA_TCP_PORTS}${EXTRA_UDP_PORTS:+ 额外UDP=$EXTRA_UDP_PORTS} SSH过渡=$SSH_TRANSITION$([ "$GOOGLE_VIA_WARP" = 1 ] && echo " Google→WARP"))"

# ---------- A. 服务 ----------
echo "-- 服务"
for s in xray nftables fail2ban cron; do chk "systemd: $s active" systemctl is-active --quiet $s; done
if [ "$REALITY_ENABLE" = 1 ]; then
  chk "systemd: sb-reality(sing-box) active" systemctl is-active --quiet sb-reality
  chk "systemd: sb-reality enabled" systemctl is-enabled --quiet sb-reality
  ! systemctl is-active --quiet xray@reality && ok "systemd: xray@reality 未运行" || bad "systemd: xray@reality 正在运行（应由 sb-reality 提供 REALITY）"
fi
chk "systemd: skyline-cert-check.timer active" systemctl is-active --quiet skyline-cert-check.timer
[ "$AUTO_UPDATES" = 1 ] && chk "systemd: apt-daily-upgrade.timer active" systemctl is-active --quiet apt-daily-upgrade.timer
SSHU=ssh; systemctl cat ssh.service >/dev/null 2>&1 || SSHU=sshd
chk "systemd: $SSHU active" systemctl is-active --quiet $SSHU
if [ $SKIP_WARP = 0 ]; then chk "systemd: warp-svc active" systemctl is-active --quiet warp-svc; chk "systemd: warp-watchdog.timer active" systemctl is-active --quiet warp-watchdog.timer; fi
[ "${WITH_SUB:-0}" = 1 ] && chk "systemd: skyline-sub active" systemctl is-active --quiet skyline-sub
[ "${WITH_SUB:-0}" = 1 ] && chk "订阅端点监听 TCP 443" bash -c 'for _ in 1 2 3 4 5 6 7 8 9 10; do ss -Hltn "sport = :443" | grep -q . && exit 0; sleep 1; done; exit 1'

# ---------- B. 版本 ----------
echo "-- 版本钉死"
xv=$(/usr/local/bin/xray version 2>/dev/null | awk 'NR==1{print $2}')
[ "$xv" = "$XRAY_VERSION" ] && ok "xray $xv" || bad "xray 版本 '$xv' != 钉死 $XRAY_VERSION"
[ "$(sha256sum /usr/local/bin/xray | cut -d' ' -f1)" = "$XRAY_BIN_SHA256_AMD64" ] && ok "xray 二进制 sha256 匹配" || bad "xray 二进制 sha256 不匹配"
if [ "$REALITY_ENABLE" = 1 ]; then
  sv=$(/usr/local/bin/sing-box version 2>/dev/null | awk 'NR==1{print $3}')
  [ "$sv" = "$SINGBOX_VERSION" ] && ok "sing-box $sv" || bad "sing-box 版本 '$sv' != 钉死 $SINGBOX_VERSION"
  [ "$(sha256sum /usr/local/bin/sing-box 2>/dev/null | cut -d' ' -f1)" = "$SINGBOX_BIN_SHA256_AMD64" ] && ok "sing-box 二进制 sha256 匹配" || bad "sing-box 二进制 sha256 不匹配"
fi
if [ $SKIP_WARP = 0 ]; then
  wv=$(dpkg-query -W -f='${Version}' cloudflare-warp 2>/dev/null || true)
  [ "$wv" = "$WARP_VERSION" ] && ok "cloudflare-warp $wv" || wrn "cloudflare-warp '$wv' != 钉死 $WARP_VERSION"
fi

# ---------- C. 监听 / 防火墙 ----------
echo "-- 端口与防火墙"
chk "HY2 UDP $HY2_PORT 由 xray 监听" bash -c "ss -Hlunp 'sport = :$HY2_PORT' | grep -q xray"
[ -n "${FALLBACK_PORT:-}" ] && chk "备用 UDP $FALLBACK_PORT 由 xray 监听" bash -c "ss -Hlunp 'sport = :$FALLBACK_PORT' | grep -q xray"
chk "sshd 监听 TCP $SSH_PORT" bash -c "ss -Hltn 'sport = :$SSH_PORT' | grep -q ."
if [ $SSH_TRANSITION = 0 ]; then chk "旧 SSH 22 已关闭(无监听)" bash -c "! ss -Hltn 'sport = :22' | grep -q ."; else wrn "SSH 22 仍在过渡放行（确认新端口可登录后运行 deploy-skyline.sh --close-ssh22）"; fi
for xp in $(echo "${EXTRA_TCP_PORTS:-}" | tr ',' ' '); do chk "额外 TCP $xp 已在 nft inet skyline 放行 (EXTRA_TCP_PORTS)" bash -c "nft list chain inet skyline input | grep -q 'tcp dport $xp ct state new accept'"; done
for xp in $(echo "${EXTRA_UDP_PORTS:-}" | tr ',' ' '); do chk "额外 UDP $xp 已在 nft inet skyline 放行 (EXTRA_UDP_PORTS)" bash -c "nft list chain inet skyline input | grep -q 'udp dport $xp accept'"; done
if [ -n "${SPEEDTEST_PORT:-}" ]; then   # 测速端（tools/speedtest-port.sh）：默认关闭，只允许临时窗口（运行时规则 + 定时自动关）
  chk "测速端口 $SPEEDTEST_PORT 未写入 /etc/nftables.conf（默认关闭）" bash -c "! grep -qE 'dport $SPEEDTEST_PORT( |\$)' /etc/nftables.conf"
  chk "测速服务 ${SPEEDTEST_SERVICE:-tracewing} 未设开机自启" bash -c "! systemctl is-enabled --quiet '${SPEEDTEST_SERVICE:-tracewing}' 2>/dev/null"
  if nft list chain inet skyline input 2>/dev/null | grep -q 'speedtest-window' || systemctl is-active --quiet "${SPEEDTEST_SERVICE:-tracewing}"; then
    wrn "测速窗口开着（${SPEEDTEST_SERVICE:-tracewing} / 端口 $SPEEDTEST_PORT；到点自动关，立即关: tools/speedtest-port.sh --close）"
  else ok "测速窗口关闭（${SPEEDTEST_SERVICE:-tracewing} 停止、端口 $SPEEDTEST_PORT 不放行）"; fi
fi
chk "nftables 表 inet skyline 默认 drop" bash -c "nft list chain inet skyline input | grep -q 'policy drop'"
SSHD_T="$(sshd -T 2>/dev/null || true)"; export SSHD_T   # 先落变量再 grep：避免 pipefail + grep -q 提前退出造成 SIGPIPE 误报
if [ -z "${KEY_ONLY:-}" ] && [ -e /etc/ssh/sshd_config.d/05-key-only.conf ]; then KEY_ONLY=1; fi   # 旧 state 没有该变量：按线上文件推断
if [ "${KEY_ONLY:-0}" = 1 ]; then
  chk "sshd -T key-only: 密码与键盘交互登录已关闭" bash -c 'grep -q "^passwordauthentication no" <<<"$SSHD_T" && grep -q "^kbdinteractiveauthentication no" <<<"$SSHD_T"'
  chk "sshd -T key-only: root 仅允许密钥" bash -c 'grep -qE "^permitrootlogin (without-password|prohibit-password)" <<<"$SSHD_T"'
else
  chk "sshd -T 密码登录保持开启(未启用 --key-only)" bash -c 'grep -q "^passwordauthentication yes" <<<"$SSHD_T"'
fi
chk "sshd -T pubkeyauthentication yes" bash -c 'grep -q "^pubkeyauthentication yes" <<<"$SSHD_T"'
chk "fail2ban sshd jail 运行" bash -c "fail2ban-client status sshd"
chk "fail2ban recidive jail 运行" bash -c "fail2ban-client status recidive"
chk "sshd 加固: X11Forwarding no / 禁 TCP+agent 转发" bash -c 'grep -q "^x11forwarding no" <<<"$SSHD_T" && grep -q "^allowtcpforwarding no" <<<"$SSHD_T" && grep -q "^allowagentforwarding no" <<<"$SSHD_T"'
chk "sshd 加固: MaxAuthTries 3 / LoginGraceTime 30" bash -c 'grep -q "^maxauthtries 3" <<<"$SSHD_T" && grep -q "^logingracetime 30" <<<"$SSHD_T"'
if systemd-detect-virt -cq 2>/dev/null; then
  wrn "容器环境：net.core.* / nf_conntrack sysctl 由宿主机决定，跳过实际值检查（只检查 /etc/sysctl.d/99-skyline-net.conf 存在）"
  chk "sysctl 配置文件存在" test -f /etc/sysctl.d/99-skyline-net.conf
else
  chk "sysctl: UDP 缓冲 rmem_max/wmem_max >= 16MB" bash -c "[ \$(sysctl -n net.core.rmem_max) -ge 16777216 ] && [ \$(sysctl -n net.core.wmem_max) -ge 16777216 ]"
  chk "sysctl: netdev_max_backlog >= 16384" bash -c "[ \$(sysctl -n net.core.netdev_max_backlog) -ge 16384 ]"
  chk "sysctl: nf_conntrack_max >= 131072" bash -c "[ \$(sysctl -n net.netfilter.nf_conntrack_max) -ge 131072 ]"
fi
if [ -n "${HOP_RANGE:-}" ]; then
  chk "端口跳跃: nft skyline_nat 把 UDP $HOP_RANGE 重定向到 $HY2_PORT" bash -c "nft list table inet skyline_nat | grep -q 'redirect to :$HY2_PORT'"
  chk "端口跳跃: 跳跃段不与临时端口范围重叠" bash -c "read -r a b < /proc/sys/net/ipv4/ip_local_port_range; [ ${HOP_RANGE#*-} -lt \$a ] || [ ${HOP_RANGE%-*} -gt \$b ]"
fi
bbr=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true); [ "$bbr" = bbr ] && ok "BBR 已启用" || wrn "BBR 未启用($bbr)"

# ---------- D. 证书 ----------
echo "-- 证书"
CD="/etc/xray/certs/$DOMAIN"
if [ -s "$CD/fullchain.pem" ]; then
  if [ -e "$CD/SELF_SIGNED" ]; then wrn "当前是自签名证书（--skip-cert 部署）"; else
    chk "证书 SAN 含 $DOMAIN" bash -c "openssl x509 -in $CD/fullchain.pem -noout -ext subjectAltName | grep -q 'DNS:$DOMAIN'"
    chk "证书剩余有效期 > 14 天" openssl x509 -in "$CD/fullchain.pem" -noout -checkend $((14*86400))
    iss=$(openssl x509 -in "$CD/fullchain.pem" -noout -issuer 2>/dev/null); case "$iss" in *"Let's Encrypt"*) ok "颁发者 Let's Encrypt";; *) wrn "颁发者不是 Let's Encrypt: $iss";; esac
  fi
  [ "$(stat -c '%a %G' "$CD/key.pem")" = "640 xray" ] && ok "key.pem 权限 640 root:xray" || bad "key.pem 权限异常: $(stat -c '%a %U:%G' "$CD/key.pem")"
else bad "证书不存在: $CD/fullchain.pem"; fi
if [ $SKIP_CERT = 0 ]; then
  chk "续期 cron 存在" bash -c "crontab -l | grep -q renew-cert.sh"
  CRON_WANT="$(cert_renew_cron_line "$SKYLINE_DIR")"
  [ "$(crontab -l 2>/dev/null | grep -F renew-cert.sh)" = "$CRON_WANT" ] && ok "续期 cron 每天一次: 北京时间 $CERT_RENEW_AT（服务器本地 $(echo "$CRON_WANT" | awk '{printf "%02d:%02d", $2, $1}')）" || wrn "续期 cron 与 CERT_RENEW_AT=$CERT_RENEW_AT 不一致（tools/apply-host-tune.sh --apply 修正）"
  [ -x /root/.acme.sh/acme.sh ] && ok "acme.sh 已安装" || bad "acme.sh 缺失"
  chk "证书告警检查脚本存在" test -x /usr/local/sbin/skyline-cert-check.sh
fi

# ---------- E. WARP ----------
if [ $SKIP_WARP = 0 ]; then
  echo "-- WARP"
  tr=$(curl -fsS --max-time 10 --proxy "socks5h://127.0.0.1:$WARP_SOCKS_PORT" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
  echo "$tr" | grep -q '^warp=on' && ok "127.0.0.1:$WARP_SOCKS_PORT 出口 warp=on" || bad "WARP 本地代理 trace 没有 warp=on"
  # 出口 IP 检查：直连出口 vs WARP 出口必须不同（否则 AI 流量没走 WARP）
  dip=$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)
  wip=$(curl -fsS --max-time 10 --proxy "socks5h://127.0.0.1:$WARP_SOCKS_PORT" https://api.ipify.org 2>/dev/null || true)
  if [ -n "$dip" ] && [ -n "$wip" ]; then
    [ "$dip" != "$wip" ] && ok "出口 IP 检查: 直连=$dip ≠ WARP=$wip" || bad "出口 IP 检查: 直连与 WARP 出口相同($dip)，AI 流量未经 WARP"
    [ "$dip" = "$SERVER_IP" ] && ok "直连出口 = SERVER_IP" || wrn "直连出口 $dip != SERVER_IP $SERVER_IP（NAT/多 IP？）"
  else wrn "出口 IP 检查：ipify 不可达（dip='$dip' wip='$wip'）"; fi
  if [ "$GOOGLE_VIA_WARP" = 1 ]; then   # 参考基线（只提示不判失败）：本机直连 Google 是否被判成大陆
    gl=$(curl -sS -o /dev/null --max-time 10 -w '%{redirect_url}' https://www.google.com/ 2>/dev/null || true)
    if grep -qiE 'google\.com\.hk|hkredirect|google\.cn' <<<"$gl"; then ok "基线: 本机直连 www.google.com 跳 google.com.hk（IP 被 Google 判成大陆，GOOGLE_VIA_WARP=1 有必要）"
    else wrn "基线: 本机直连 www.google.com 未跳 hk（Google 可能已纠正 IP 地区；GOOGLE_VIA_WARP 仍开启，可考虑 --no-google-via-warp）"; fi
  fi
  warp-cli --accept-tos settings 2>/dev/null | grep -q "WarpProxy on port $WARP_SOCKS_PORT" && ok "WARP 模式: proxy 端口 $WARP_SOCKS_PORT" || bad "WARP 不是 proxy 模式/端口不对"
fi

# ---------- F. Xray 配置静态断言（fail-closed）----------
echo "-- Xray 路由断言"
C=/usr/local/etc/xray/config.json
chk "xray -test 配置有效" xray run -test -config "$C"
chk "AI 域名 UDP → block" bash -c "jq -e '.routing.rules[]|select(.network==\"udp\" and .outboundTag==\"block\" and (.domain|length>0))' $C"
chk "AI 域名 TCP → warp-official" bash -c "jq -e '.routing.rules[]|select(.network==\"tcp\" and .outboundTag==\"warp-official\" and (.domain|length>0))' $C"
chk "无 balancer / fallback (fail-closed)" bash -c "jq -e '(.routing.balancers // []) | length == 0' $C"
if diff <(jq -r '.routing.rules[]|select(.outboundTag=="warp-official" and has("domain"))|.domain[]' "$C" | sort) <(warp_domains_expected | sed 's/^/domain:/' | sort) >/dev/null; then ok "WARP 域名清单与工具包一致（AI$([ "$GOOGLE_VIA_WARP" = 1 ] && echo " + Google 全家")）"; else bad "WARP 域名清单与 config/ai-domains.txt$([ "$GOOGLE_VIA_WARP" = 1 ] && echo " + google-domains.txt") 不一致"; fi
if [ "$GOOGLE_VIA_WARP" = 1 ]; then
  chk "Google 全家 UDP(QUIC) → block / TCP → warp-official (GOOGLE_VIA_WARP=1)" bash -c "jq -e '([.routing.rules[]|select(.network==\"udp\" and .outboundTag==\"block\" and ((.domain // [])|index(\"domain:googleapis.com\")))]|length>=1) and ([.routing.rules[]|select(.network==\"tcp\" and .outboundTag==\"warp-official\" and ((.domain // [])|index(\"domain:google.com\")))]|length>=1)' $C"
else
  chk "Google 全家未走 WARP (GOOGLE_VIA_WARP=0)" bash -c "! jq -e '[.routing.rules[]|select(has(\"domain\"))|.domain[]]|index(\"domain:googleapis.com\")' $C"
fi
if [ "$STREAM_TUNE" = 1 ]; then
  chk "长连接调优: Xray connIdle=1800 / direct keepalive 30s (STREAM_TUNE=1)" bash -c "jq -e '.policy.levels[\"0\"].connIdle==1800 and ([.outbounds[]|select(.tag==\"direct\")|.streamSettings.sockopt.tcpKeepAliveIdle]==[30])' $C"
else
  chk "长连接调优未启用 (STREAM_TUNE=0): 无 policy 覆盖" bash -c "jq -e '.policy == null' $C"
fi
if [ "$RITHMIC_PIN" = 1 ]; then
  chk "Rithmic/ATAS 钉死 direct，且排在 WARP 规则之前 (RITHMIC_PIN=1)" bash -c "jq -e '([.routing.rules|to_entries[]|select(.value.outboundTag==\"direct\" and ((.value.domain // [])|index(\"domain:rithmic.com\")))|.key]|first) < ([.routing.rules|to_entries[]|select(.value.outboundTag==\"warp-official\")|.key]|first)' $C"
else
  chk "Rithmic/ATAS 钉死未启用 (RITHMIC_PIN=0)" bash -c "! jq -e '[.routing.rules[]|(.domain // [])[]]|index(\"domain:rithmic.com\")' $C"
fi
if [ "$TCP_TUNE" = 1 ]; then
  chk "TCP sysctl 调优文件存在 (TCP_TUNE=1): /etc/sysctl.d/99-skyline-tcp.conf" test -f /etc/sysctl.d/99-skyline-tcp.conf
  if ! systemd-detect-virt -cq 2>/dev/null; then
    chk "sysctl: TCP 长连接 slow_start_after_idle=0 / mtu_probing=1 / keepalive_time<=300" bash -c "[ \$(sysctl -n net.ipv4.tcp_slow_start_after_idle) = 0 ] && [ \$(sysctl -n net.ipv4.tcp_mtu_probing) -ge 1 ] && [ \$(sysctl -n net.ipv4.tcp_keepalive_time) -le 300 ]"
  fi
else
  chk "TCP sysctl 调优未启用 (TCP_TUNE=0): 无 99-skyline-tcp.conf" bash -c "[ ! -e /etc/sysctl.d/99-skyline-tcp.conf ]"
fi
if [ "$MASQ_MODE" != none ]; then chk "HY2 伪装(masquerade)已配置: $MASQ_MODE" bash -c "jq -e '.inbounds[]|select(.protocol==\"hysteria\")|.streamSettings.hysteriaSettings.masquerade.type==\"$MASQ_MODE\"' $C"; else wrn "HY2 未配置伪装(masquerade)"; fi
if [ "$ACCESS_LOG" = off ]; then
  chk "xray 访问日志已关闭" bash -c "jq -e '.log.access==\"none\"' $C"
  [ ! -s /var/log/xray/access.log ] && ok "无遗留访问日志内容" || wrn "/var/log/xray/access.log 仍有内容（deploy-skyline.sh 会清空）"
fi
if [ "$REALITY_ENABLE" = 1 ]; then
  SB=/etc/sing-box-reality/config.json
  chk "REALITY: sing-box 监听 TCP $REALITY_PORT" bash -c "ss -Hltnp 'sport = :$REALITY_PORT' | grep -q sing-box"
  [ "$REALITY_PORT" = 443 ] || chk "REALITY: nft 放行 TCP $REALITY_PORT (REALITY_PORT)" bash -c "nft list chain inet skyline input | grep -q 'tcp dport $REALITY_PORT ct state new accept'"
  chk "REALITY: sing-box check 配置有效" /usr/local/bin/sing-box check -c "$SB"
  [ "$(stat -c '%a %U:%G' "$SB" 2>/dev/null)" = "640 root:xray" ] && ok "REALITY: config.json 权限 640 root:xray" || bad "REALITY: config.json 权限异常: $(stat -c '%a %U:%G' "$SB" 2>/dev/null)"
  chk "REALITY: AI 域名 UDP reject / TCP → warp-official(与 HY2 同样路由)" bash -c "jq -e '([.route.rules[]|select(.outbound==\"warp-official\" and (.domain_suffix|length>0))]|length>=1) and ([.route.rules[]|select(.action==\"reject\" and .network==\"udp\" and (.domain_suffix|length>0))]|length>=1)' $SB"
  chk "REALITY: 第一条规则 sniff、第二条私网 reject、final=direct" bash -c "jq -e '.route.rules[0].action==\"sniff\" and .route.rules[1].ip_is_private==true and .route.rules[1].action==\"reject\" and .route.final==\"direct\"' $SB"
  if diff <(jq -r '.route.rules[]|select(.outbound=="warp-official")|.domain_suffix[]' "$SB" | sort) <(warp_domains_expected | sort) >/dev/null; then ok "REALITY: WARP 域名清单与工具包一致（AI$([ "$GOOGLE_VIA_WARP" = 1 ] && echo " + Google 全家")）"; else bad "REALITY: WARP 域名清单与工具包不一致"; fi
  if [ "$GOOGLE_VIA_WARP" = 1 ]; then
    chk "REALITY: Google 全家 UDP(QUIC) reject / TCP → warp-official (GOOGLE_VIA_WARP=1)" bash -c "jq -e '([.route.rules[]|select(.action==\"reject\" and .network==\"udp\" and ((.domain_suffix // [])|index(\"googleapis.com\")))]|length>=1) and ([.route.rules[]|select(.outbound==\"warp-official\" and ((.domain_suffix // [])|index(\"google.com\")))]|length>=1)' $SB"
  else
    chk "REALITY: Google 全家未走 WARP (GOOGLE_VIA_WARP=0)" bash -c "! jq -e '[.route.rules[]|select(has(\"domain_suffix\"))|.domain_suffix[]]|index(\"googleapis.com\")' $SB"
  fi
  if [ "$STREAM_TUNE" = 1 ]; then
    chk "REALITY 长连接调优: 入站 keepalive 60s / direct 30s" bash -c "jq -e '.inbounds[0].tcp_keep_alive==\"60s\" and ([.outbounds[]|select(.tag==\"direct\")|.tcp_keep_alive]==[\"30s\"])' $SB"
  fi
  if [ "$RITHMIC_PIN" = 1 ]; then
    chk "REALITY: Rithmic/ATAS 钉死 direct 在 WARP 规则前 (RITHMIC_PIN=1)" bash -c "jq -e '([.route.rules|to_entries[]|select(.value.outbound==\"direct\" and ((.value.domain_suffix // [])|index(\"rithmic.com\")))|.key]|first) < ([.route.rules|to_entries[]|select(.value.outbound==\"warp-official\")|.key]|first)' $SB"
  fi
  [ -e /usr/local/etc/xray/reality.json ] && wrn "存在旧 xray REALITY 配置 /usr/local/etc/xray/reality.json（含私钥；禁止自动清理，必须独立迁移评审）"
  [ -e /etc/systemd/system/xray@.service ] && wrn "存在旧 xray 实例模板 /etc/systemd/system/xray@.service（禁止自动清理，必须独立迁移评审）"
  rcn=$(timeout 15 openssl s_client -connect 127.0.0.1:$REALITY_PORT -servername "$REALITY_DEST" </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || true)
  [ -n "$rcn" ] && ok "REALITY: 未授权探测看到的是真实站点证书 ($rcn)" || wrn "REALITY: 探测未拿到目标站证书（目标不可达或被限速？）"

  # ---- REALITY 端到端：sing-box 客户端 与 Xray 客户端都要能连上（回环到本机公网 IP:$REALITY_PORT），AI 域名必须 warp=on ----
  # 为什么两个都测：Xray 26.10.21 的 REALITY 服务端曾拒绝 sing-box 1.14.4 客户端（手机 NetProxy 用 sing-box），只测 Xray 客户端会漏报。
  echo "-- REALITY 端到端 (sing-box 客户端 + xray 客户端)"
  if [ -z "${REALITY_PUBLIC_KEY:-}" ] && [ -n "${REALITY_PRIVATE_KEY:-}" ]; then
    REALITY_PUBLIC_KEY=$(/usr/local/bin/xray x25519 -i "$REALITY_PRIVATE_KEY" 2>/dev/null | awk -F': *' 'tolower($1) ~ /(public|password)/ {print $2}' | tr -d '[:space:]')
  fi
  RT=$(mktemp -d); chmod 700 "$RT"
  RTARGET=$SERVER_IP; ip -o addr 2>/dev/null | grep -qw "$SERVER_IP" || RTARGET=127.0.0.1
  reality_client_cfg() { # $1=singbox|xray $2=socks port -> stdout
    if [ "$1" = singbox ]; then
      jq -n --arg h "$RTARGET" --arg u "$REALITY_UUID" --arg d "$REALITY_DEST" --arg pk "$REALITY_PUBLIC_KEY" --arg sid "$REALITY_SHORT_ID" --argjson p "$2" --argjson rp "$REALITY_PORT" '
        {log:{level:"error"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$p}],
         outbounds:[{type:"vless",tag:"proxy",server:$h,server_port:$rp,uuid:$u,flow:"xtls-rprx-vision",
           tls:{enabled:true,server_name:$d,utls:{enabled:true,fingerprint:"chrome"},reality:{enabled:true,public_key:$pk,short_id:$sid}}}]}'
    else
      jq -n --arg h "$RTARGET" --arg u "$REALITY_UUID" --arg d "$REALITY_DEST" --arg pk "$REALITY_PUBLIC_KEY" --arg sid "$REALITY_SHORT_ID" --argjson p "$2" --argjson rp "$REALITY_PORT" '
        {log:{loglevel:"error"},inbounds:[{listen:"127.0.0.1",port:$p,protocol:"socks",settings:{udp:false}}],
         outbounds:[{protocol:"vless",settings:{vnext:[{address:$h,port:$rp,users:[{id:$u,encryption:"none",flow:"xtls-rprx-vision"}]}]},
           streamSettings:{network:"tcp",security:"reality",realitySettings:{serverName:$d,fingerprint:"chrome",publicKey:$pk,shortId:$sid}}}]}'
    fi
  }
  for kind in singbox xray; do
    rp=$(shuf -i 40000-49999 -n1)
    reality_client_cfg $kind "$rp" > "$RT/$kind.json"
    if [ $kind = singbox ]; then /usr/local/bin/sing-box run -c "$RT/$kind.json" >"$RT/$kind.log" 2>&1 & else /usr/local/bin/xray run -config "$RT/$kind.json" >"$RT/$kind.log" 2>&1 & fi
    cp_=$!
    sleep 2
    RP="--socks5-hostname 127.0.0.1:$rp"
    # 非 AI 站点：REALITY 握手/认证 + direct 出口（warp=off）
    nt=$(curl -fsS --max-time 15 $RP https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    if grep -q '^warp=' <<<"$nt"; then
      ok "REALITY[$kind 客户端]: 握手/认证通过，非 AI 站点可达"
      if [ $SKIP_WARP = 0 ]; then grep -q '^warp=off' <<<"$nt" && ok "REALITY[$kind 客户端]: 非 AI 站点走 direct (warp=off)" || bad "REALITY[$kind 客户端]: 非 AI 站点不是 warp=off（AI 路由范围过大？）"; fi
    elif [ $SKIP_WARP = 1 ]; then wrn "REALITY[$kind 客户端]: 非 AI 站点不可达（--skip-warp，测试环境可能无外网）: $(tail -n2 "$RT/$kind.log" | tr '\n' ' ' | sed -E 's/[0-9a-f]{8}-[0-9a-f-]{27}/<id>/g' | cut -c1-200)"
    else bad "REALITY[$kind 客户端]: 连不上 REALITY 入站（认证失败/服务端拒绝？）: $(tail -n2 "$RT/$kind.log" | tr '\n' ' ' | sed -E 's/[0-9a-f]{8}-[0-9a-f-]{27}/<id>/g' | cut -c1-200)"; fi
    if [ $SKIP_WARP = 0 ]; then
      got=""; for ai in claude.ai chatgpt.com; do
        at=$(curl -fsS --max-time 15 $RP "https://$ai/cdn-cgi/trace" 2>/dev/null || true)
        grep -q '^warp=on' <<<"$at" && { got=$ai; break; }
      done
      [ -n "$got" ] && ok "REALITY[$kind 客户端]: AI 域名 $got 经 WARP (warp=on)" || bad "REALITY[$kind 客户端]: AI 域名(claude.ai/chatgpt.com)没有得到 warp=on"
      [ "$GOOGLE_VIA_WARP" = 1 ] && google_e2e "REALITY[$kind 客户端] Google→WARP" "$RP"
    fi
    kill "$cp_" 2>/dev/null; wait "$cp_" 2>/dev/null
  done
  rm -rf "$RT"
fi
chk "第一条规则是私网 block" bash -c "jq -e '.routing.rules[0].outboundTag==\"block\"' $C"
chk "默认出站 = direct(第一个 outbound)" bash -c "jq -e '.outbounds[0].tag==\"direct\"' $C"

# ---------- F2. HY2 端到端：sing-box hysteria2 客户端回环连 HY2 入站（主端口 + 备用端口）----------
if [ -x /usr/local/bin/sing-box ] && [ -n "${HY2_PASSWORD:-}" ]; then
  echo "-- HY2 端到端 (sing-box hysteria2 客户端)"
  HT=$(mktemp -d); chmod 700 "$HT"
  HTARGET=$SERVER_IP; ip -o addr 2>/dev/null | grep -qw "$SERVER_IP" || HTARGET=127.0.0.1
  for hp in "$HY2_PORT" ${FALLBACK_PORT:-}; do
    rp=$(shuf -i 40000-49999 -n1)
    jq -n --arg h "$HTARGET" --arg pw "$HY2_PASSWORD" --arg d "$DOMAIN" --argjson hp "$hp" --argjson p "$rp" --argjson ins "$([ $SKIP_CERT = 1 ] && echo true || echo false)" '
      {log:{level:"error"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$p}],
       outbounds:[{type:"hysteria2",tag:"proxy",server:$h,server_port:$hp,password:$pw,tls:{enabled:true,server_name:$d,insecure:$ins}}]}' > "$HT/hy2-$hp.json"
    /usr/local/bin/sing-box run -c "$HT/hy2-$hp.json" >"$HT/hy2-$hp.log" 2>&1 & cp_=$!
    sleep 2
    RP="--socks5-hostname 127.0.0.1:$rp"
    nt=$(curl -fsS --max-time 15 $RP https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    if grep -q '^warp=' <<<"$nt"; then
      ok "HY2[UDP $hp]: sing-box 客户端握手/认证通过，非 AI 站点可达"
      if [ $SKIP_WARP = 0 ]; then grep -q '^warp=off' <<<"$nt" && ok "HY2[UDP $hp]: 非 AI 站点走 direct (warp=off)" || bad "HY2[UDP $hp]: 非 AI 站点不是 warp=off"; fi
    elif [ $SKIP_WARP = 1 ]; then wrn "HY2[UDP $hp]: 非 AI 站点不可达（--skip-warp，测试环境可能无外网）"
    else bad "HY2[UDP $hp]: sing-box 客户端连不上 HY2 入站: $(tail -n2 "$HT/hy2-$hp.log" | tr '\n' ' ' | sed -E "s#$HY2_PASSWORD#<pw>#g" | cut -c1-200)"; fi
    if [ $SKIP_WARP = 0 ]; then
      got=""; for ai in claude.ai chatgpt.com; do
        at=$(curl -fsS --max-time 15 $RP "https://$ai/cdn-cgi/trace" 2>/dev/null || true)
        grep -q '^warp=on' <<<"$at" && { got=$ai; break; }
      done
      [ -n "$got" ] && ok "HY2[UDP $hp]: AI 域名 $got 经 WARP (warp=on)" || bad "HY2[UDP $hp]: AI 域名没有得到 warp=on"
      [ "$GOOGLE_VIA_WARP" = 1 ] && google_e2e "HY2[UDP $hp] Google→WARP" "$RP"
    fi
    kill "$cp_" 2>/dev/null; wait "$cp_" 2>/dev/null
  done
  rm -rf "$HT"
else wrn "跳过 HY2 端到端（缺 /usr/local/bin/sing-box 或 HY2 密码；默认部署会装 sing-box，--no-reality 时不装）"; fi

# ---------- F3. 调优 / 冷备 / 监测（tuning-research 2026-10）----------
echo "-- fq / Salamander 冷备 / 回程监测 / REALITY 备用目标"
if [ "${FQ_FLOW_LIMIT:-0}" != 0 ]; then
  chk "systemd: skyline-fq-tune enabled（开机后重设 fq flow_limit=$FQ_FLOW_LIMIT）" systemctl is-enabled --quiet skyline-fq-tune
  if fqs=$(/usr/local/sbin/skyline-fq-tune.sh status 2>&1); then ok "fq flow_limit 全部 = $FQ_FLOW_LIMIT（$(tail -1 <<<"$fqs")）"; else bad "fq flow_limit 未生效: $(tr '\n' ' ' <<<"$fqs" | cut -c1-200)"; fi
else
  [ -e /etc/systemd/system/skyline-fq-tune.service ] && wrn "FQ_FLOW_LIMIT=0 但 skyline-fq-tune.service 仍存在（tools/apply-fq-tune.sh --disable）" || ok "FQ_FLOW_LIMIT=0（未调 fq，内核默认 flow_limit）"
fi
if [ -n "${SALAMANDER_PORT:-}" ]; then
  if [ "${SALAMANDER_ENABLE:-0}" = 1 ]; then
    chk "Salamander 冷备: xray-salamander active" systemctl is-active --quiet xray-salamander
    chk "Salamander 冷备: 监听 UDP $SALAMANDER_PORT" bash -c "ss -Hlun 'sport = :$SALAMANDER_PORT' | grep -q ."
    chk "Salamander 冷备: nft 放行 UDP $SALAMANDER_PORT" bash -c "nft list table inet skyline | grep -q 'udp dport $SALAMANDER_PORT accept'"
    if [ -x /usr/local/bin/sing-box ] && [ -n "${SALAMANDER_PASSWORD:-}" ]; then
      HT=$(mktemp -d); chmod 700 "$HT"; rp=$(shuf -i 40000-49999 -n1)
      jq -n --arg pw "$HY2_PASSWORD" --arg op "$SALAMANDER_PASSWORD" --arg d "$DOMAIN" --argjson hp "$SALAMANDER_PORT" --argjson p "$rp" --argjson ins "$([ $SKIP_CERT = 1 ] && echo true || echo false)" '
        {log:{level:"error"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$p}],
         outbounds:[{type:"hysteria2",tag:"proxy",server:"127.0.0.1",server_port:$hp,password:$pw,obfs:{type:"salamander",password:$op},tls:{enabled:true,server_name:$d,insecure:$ins}}]}' > "$HT/s.json"
      /usr/local/bin/sing-box run -c "$HT/s.json" >"$HT/s.log" 2>&1 & cp_=$!
      sleep 2
      code=$(curl -sS -o /dev/null --max-time 15 --socks5-hostname "127.0.0.1:$rp" -w '%{http_code}' https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
      [ "$code" = 200 ] && ok "Salamander 冷备端到端: sing-box obfs 客户端可用（HTTP 200）" || bad "Salamander 冷备端到端失败（HTTP '${code:-无}'）"
      kill "$cp_" 2>/dev/null; wait "$cp_" 2>/dev/null; rm -rf "$HT"
    fi
  else
    ! systemctl is-active --quiet xray-salamander && ok "Salamander 冷备: 未运行（SALAMANDER_ENABLE=0，冷备）" || bad "Salamander 冷备: SALAMANDER_ENABLE=0 但 xray-salamander 在运行"
    ! systemctl is-enabled --quiet xray-salamander 2>/dev/null && ok "Salamander 冷备: 未设开机自启" || bad "Salamander 冷备: SALAMANDER_ENABLE=0 但已 enable"
    ! ss -Hlun "sport = :$SALAMANDER_PORT" | grep -q . && ok "Salamander 冷备: UDP $SALAMANDER_PORT 无监听" || bad "Salamander 冷备: UDP $SALAMANDER_PORT 有进程监听"
    ! nft list table inet skyline 2>/dev/null | grep -q "dport $SALAMANDER_PORT " && ok "Salamander 冷备: nft 未放行 UDP $SALAMANDER_PORT" || bad "Salamander 冷备: SALAMANDER_ENABLE=0 但 nft 放行了 $SALAMANDER_PORT"
  fi
  [ -n "${SALAMANDER_PASSWORD:-}" ] && ok "Salamander 冷备: 混淆密码已在 secrets" || bad "Salamander 冷备: 缺 SALAMANDER_PASSWORD"
fi
if [ "${ROUTE_MONITOR:-0}" = 1 ]; then
  chk "systemd: skyline-route-monitor.timer active" systemctl is-active --quiet skyline-route-monitor.timer
  chk "systemd: skyline-route-monitor.timer enabled" systemctl is-enabled --quiet skyline-route-monitor.timer
  [ "$(sha256sum /usr/local/bin/nexttrace 2>/dev/null | cut -d' ' -f1)" = "$NEXTTRACE_BIN_SHA256_AMD64" ] && ok "nexttrace $NEXTTRACE_VERSION sha256 匹配（官方 release 钉死）" || bad "nexttrace 缺失或 sha256 不匹配"
  [ "$(stat -c %a "$SKYLINE_DIR/monitor" 2>/dev/null)" = 700 ] && ok "监测日志目录 $SKYLINE_DIR/monitor (700)" || bad "监测日志目录 $SKYLINE_DIR/monitor 缺失或权限不是 700"
  nx=$(systemctl show skyline-route-monitor.timer -p NextElapseUSecRealtime --value 2>/dev/null); [ -n "$nx" ] && ok "回程监测下次运行: $nx" || wrn "回程监测 timer 无下次运行时间"
else
  [ -e /etc/systemd/system/skyline-route-monitor.timer ] && wrn "ROUTE_MONITOR=0 但 skyline-route-monitor.timer 仍存在"
fi
if [ -n "${REALITY_DEST_BACKUP:-}" ]; then
  r=$(curl -sS -o /dev/null --max-time 10 --tlsv1.3 --http2 -w '%{http_version} %{ssl_verify_result}' "https://$REALITY_DEST_BACKUP/" 2>/dev/null || true)
  [ "$r" = "2 0" ] && ok "REALITY 备用目标 $REALITY_DEST_BACKUP: TLS1.3 + h2 可用（未启用；tools/switch-reality-dest.sh --check 做完整检查）" || wrn "REALITY 备用目标 $REALITY_DEST_BACKUP 当前不满足 TLS1.3+h2（'$r'），换一个备用"
fi

# ---------- 主机稳定性 / 精简（SWAP_MB / JOURNAL_MAX / LEAN_SERVICES / OOMScoreAdjust）----------
for s in xray sb-reality; do
  pid=$(systemctl show "$s" -p MainPID --value 2>/dev/null); [ -n "$pid" ] && [ "$pid" != 0 ] || continue
  want=$(systemctl show "$s" -p OOMScoreAdjust --value 2>/dev/null)
  [ "$(cat "/proc/$pid/oom_score_adj" 2>/dev/null)" = "$want" ] && ok "$s oom_score_adj=$want（与 unit 一致）" || wrn "$s 运行中进程 oom_score_adj 与 unit($want) 不一致（tools/apply-host-tune.sh --apply）"
done
if [ "${SWAP_MB:-0}" != 0 ]; then
  chk "swap: /swapfile-skyline 已启用 (SWAP_MB=$SWAP_MB)" bash -c "swapon --show=NAME --noheadings | grep -qx /swapfile-skyline"
  chk "swap: 写入 /etc/fstab（重启后仍生效）" grep -qE '^/swapfile-skyline[[:space:]]' /etc/fstab
  [ "$(sysctl -n vm.swappiness)" = 10 ] && ok "vm.swappiness=10" || bad "vm.swappiness 不是 10"
fi
if [ -n "${JOURNAL_MAX:-}" ]; then
  chk "journald 上限 $JOURNAL_MAX 已生效" bash -c "systemd-analyze cat-config systemd/journald.conf 2>/dev/null | grep -q '^SystemMaxUse=$JOURNAL_MAX'"
fi
if [ "${LEAN_SERVICES:-0}" = 1 ]; then
  for u in multipathd.service apport.service; do
    systemctl cat "$u" >/dev/null 2>&1 || continue
    if systemctl is-active --quiet "$u"; then
      [ "$u" = multipathd.service ] && command -v multipath >/dev/null 2>&1 && [ -n "$(multipath -ll 2>/dev/null)" ] && { ok "$u 保留（有多路径设备）"; continue; }
      wrn "LEAN_SERVICES=1 但 $u 仍在运行"
    else ok "$u 已停用 (LEAN_SERVICES=1)"; fi
  done
fi

# ---------- 陈旧备份副本 ----------
stale=$(find /root /usr/local/etc/xray -maxdepth 1 -type f \( -name '*.bak' -o -name '*.orig' -o -name '*.old' -o -name '*.debug' \) 2>/dev/null | tr '\n' ' ')
[ -z "$stale" ] && ok "无遗留 .bak/.orig 凭据副本" || wrn "存在陈旧副本: $stale（tools/cleanup-stale.sh 查看/销毁）"

# ---------- G. 文件漂移（线上 vs 期望渲染）----------
echo "-- 文件漂移 (线上文件 vs 工具包渲染结果)"
EXP=$(mktemp -d); trap 'rm -rf "$EXP"' EXIT
export WITH_SUB; [ -f /etc/systemd/system/skyline-sub.service ] && WITH_SUB=1
render_all "$EXP" >/dev/null 2>&1 || { bad "渲染期望配置失败"; }
mask() { sed -E "s#${HY2_PASSWORD:-__none__}#<HY2_PASSWORD>#g; s#${SALAMANDER_PASSWORD:-__none__}#<SALAMANDER_PASSWORD>#g; s#\"pass\": \"[^\"]*\"#\"pass\": \"<masked>\"#g; s#\"(private_key|uuid|short_id|public_key|password)\": \"[^\"]*\"#\"\1\": \"<masked>\"#g; s#^([[:space:]]*[-+ ]?[[:space:]]*)\"[0-9a-f]{16}\",?\$#\1\"<masked>\"#; s#(${REALITY_PRIVATE_KEY:-__none__}|${REALITY_UUID:-__none__}|${REALITY_SHORT_ID:-__none__})#<masked>#g"; }
while IFS= read -r -d '' f; do
  rel=${f#"$EXP"}
  case "$rel" in /root/skyline/*) live="$SKYLINE_DIR/${rel#/root/skyline/}"; [ -e "$live" ] || live="/root/skyline-${rel#/root/skyline/}";; *) live="$rel";; esac
  if [ ! -e "$live" ]; then
    if [ $SKIP_WARP = 1 ] && case "$live" in *warp-watchdog*) true;; *) false;; esac; then wrn "--skip-warp：未安装 $live"; else bad "缺失: $live"; fi
    continue
  fi
  if cmp -s "$f" "$live"; then ok "一致: $live"
  elif [ $INFER = 1 ] && case "$live" in */10-skyline-port.conf|*/renew-cert.sh) true;; *) false;; esac; then wrn "已知的旧部署差异(--infer): $live（内容差异见 docs/live-vs-kit.md）"
  else bad "漂移: $live"; diff -u "$live" "$f" | mask | sed 's/^/        /' | head -30; fi
done < <(find "$EXP" -type f -print0 | sort -z)

# ---------- H. 可选：fail-closed 动态测试 ----------
if [ $FAILCLOSED = 1 ]; then
  echo "-- fail-closed 动态测试（会短暂停止 warp-svc！）"
  T=$(mktemp -d); port=$(shuf -i 50000-59999 -n1)
  jq --argjson p "$port" '.inbounds=[{tag:"fc-test",listen:"127.0.0.1",port:$p,protocol:"socks",settings:{auth:"noauth",udp:false},sniffing:{enabled:true,destOverride:["http","tls"]}}]
      | .routing.rules |= map(if has("inboundTag") then .inboundTag=["fc-test"] else . end) | .log={loglevel:"warning"}' "$C" > "$T/c.json"
  xray run -config "$T/c.json" >/dev/null 2>&1 & xp=$!
  sleep 2
  P="--socks5-hostname 127.0.0.1:$port"
  curl -sS -o /dev/null --max-time 15 $P https://claude.ai/ && ok "WARP 开启: claude.ai 经 WARP 可达" || wrn "WARP 开启时 claude.ai 不可达（可能被对方拦截，不一定是配置问题）"
  curl -sS -o /dev/null --max-time 15 $P https://www.cloudflare.com/cdn-cgi/trace && ok "非 AI 站点走 direct 可达" || bad "非 AI 站点不可达"
  systemctl stop warp-svc; sleep 2
  if curl -sS -o /dev/null --max-time 12 $P https://claude.ai/ 2>/dev/null; then bad "WARP 停止后 claude.ai 仍可达 → 泄漏直连! (fail-closed 失败)"; else ok "WARP 停止后 claude.ai 不可达 (fail-closed)"; fi
  curl -sS -o /dev/null --max-time 15 $P https://www.cloudflare.com/cdn-cgi/trace && ok "WARP 停止后非 AI 站点仍直连可达" || bad "非 AI 站点受影响"
  systemctl start warp-svc; sleep 3; warp-cli --accept-tos connect >/dev/null 2>&1 || true
  kill "$xp" 2>/dev/null; wait "$xp" 2>/dev/null; rm -rf "$T"
  for _ in $(seq 1 20); do curl -fsS --max-time 6 --proxy "socks5h://127.0.0.1:$WARP_SOCKS_PORT" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on' && { ok "WARP 已恢复"; break; }; sleep 2; done
fi

echo "== 结果: PASS=$PASS FAIL=$FAIL WARN=$WARN"
[ $FAIL -eq 0 ]
