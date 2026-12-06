#!/usr/bin/env bash
# 本地（无需 VPS）测试：shellcheck、模板渲染矩阵、sing-box check、nft -c、mihomo -t、订阅端点冒烟、脱敏扫描。
# 需要: bash jq openssl python3 curl；可选: shellcheck sing-box nft(需 sudo) mihomo。缺的工具会 SKIP 并说明。
set -uo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."  || exit 1
export PATH="/home/box/bin:$PATH"
P=0; F=0; S=0
ok(){ P=$((P+1)); echo "  PASS  $*"; }; bad(){ F=$((F+1)); echo "  FAIL  $*"; }; skip(){ S=$((S+1)); echo "  SKIP  $*"; }
# 提取 yaml 中指定策略组的 proxies 成员行（缩进 6 空格）
clash_group_proxies() { # $1=file $2=group-name
  awk -v n="$2" '
    $0=="  - name: "n {p=1; next}
    p && /^  - name: / {exit}
    p && $0=="    proxies:" {q=1; next}
    q && /^      - / {print; next}
    q {exit}
  ' "$1"
}
# 从 $1 去掉 AUTO 组成员行和 AUTO 组块（定版 url-test：type/url/interval/tolerance/proxies），用于与 CLIENT_AUTO_GROUP=0 对比
clash_strip_auto() {
  awk '
    $0 ~ /^      - .*-?AUTO$/ || $0=="      - AUTO" {next}
    $0=="  - name: AUTO" || $0 ~ /^  - name: .+AUTO$/ {skip=1; next}
    skip && ($0=="" || $0=="rules:" || $0 ~ /^  - name: /) {skip=0}
    skip {next}
    {print}
  ' "$1"
}
assert_mihomo_redlines() { # $1=yaml $2=label
  local y="$1" l="$2" miss=0
  grep -qE '^interface-name:' "$y" && { bad "$l: 出现 interface-name"; return; }
  grep -qE '^\s+enable:' <(sed -n '/^tun:/,/^[^[:space:]]/p' "$y") && { bad "$l: tun 段写了 enable"; return; }
  if grep -qE '^[[:space:]]*default-nameserver:' "$y"; then bad "$l: 出现 default-nameserver"; return; fi
  grep -q 'nameserver-policy:' "$y" && { bad "$l: 出现 nameserver-policy"; return; }
  grep -qE 'dns\.alidns\.com|doh\.pub|1\.12\.12\.12|120\.53\.53\.53' "$y" && { bad "$l: 出现域名型/腾讯 DoH"; return; }
  grep -q 'msftconnecttest.com' "$y" && { bad "$l: fake-ip-filter 含 msftconnecttest"; return; }
  grep -qE '"\*\.lan"|"\*\.local"|- "\*\.lan"|- "\*\.local"' "$y" && { bad "$l: fake-ip-filter 使用 *.lan/*.local"; return; }
  grep -qE '^\s+up:|^\s+down:' "$y" || true
  if grep -q 'hop-interval:' "$y"; then
    grep -qE '^    hop-interval: "[0-9]+-[0-9]+"$' "$y" && { bad "$l: hop-interval 写成了字符串区间"; return; }
    grep -qE '^    hop-interval: [0-9]+$' "$y" || { bad "$l: hop-interval 不是纯整数"; return; }
  fi
  grep -q '^find-process-mode: off$' "$y" || miss=1
  grep -q '^  use-hosts: true$' "$y" || miss=1
  grep -q '^  use-system-hosts: false$' "$y" || miss=1
  grep -q '^  "dns.msftncsi.com": 131.107.255.255$' "$y" || miss=1
  grep -q '^    - "+.lan"$' "$y" || miss=1
  grep -q '^    - "+.local"$' "$y" || miss=1
  grep -q '^    - "+.sslip.io"$' "$y" || miss=1
  grep -q '^    - "+.pool.ntp.org"$' "$y" || miss=1
  grep -q '^    - "+.msftncsi.com"$' "$y" || miss=1
  grep -q '^    - https://223.5.5.5/dns-query$' "$y" || miss=1
  grep -q '^    - https://223.6.6.6/dns-query$' "$y" || miss=1
  grep -q '^  auto-route: true$' "$y" || miss=1
  grep -q '^  auto-detect-interface: true$' "$y" || miss=1
  grep -q '^  strict-route: true$' "$y" || miss=1
  grep -q '^  stack: mixed$' "$y" || miss=1
  grep -q '^    - any:53$' "$y" || miss=1
  grep -q '^    - tcp://any:53$' "$y" || miss=1
  grep -q '^  enable: false$' "$y" || miss=1
  grep -q '^  parse-pure-ip: false$' "$y" || miss=1
  grep -q '^  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT$' "$y" || miss=1
  grep -q '^  - GEOSITE,google,PROXY$' "$y" || miss=1
  grep -q '^  - GEOSITE,private,DIRECT$' "$y" || miss=1
  grep -q '^  - GEOIP,private,DIRECT,no-resolve$' "$y" || miss=1
  grep -q '^  - GEOSITE,cn,DIRECT$' "$y" || miss=1
  grep -q '^  - GEOIP,CN,DIRECT,no-resolve$' "$y" || miss=1
  grep -q '^  - MATCH,PROXY$' "$y" || miss=1
  grep -q 'GEOIP,LAN' "$y" && { bad "$l: 仍使用 GEOIP,LAN"; return; }
  # 规则 6 级顺位：防回环 IP/域名 → 禁 QUIC →（可选 Rithmic）→ google → private/cn → MATCH
  local ipq quic goog priv match
  ipq=$(grep -n '^  - IP-CIDR,.*,DIRECT,no-resolve$' "$y" | head -1 | cut -d: -f1)
  quic=$(grep -n '^  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT$' "$y" | head -1 | cut -d: -f1)
  goog=$(grep -n '^  - GEOSITE,google,PROXY$' "$y" | head -1 | cut -d: -f1)
  priv=$(grep -n '^  - GEOSITE,private,DIRECT$' "$y" | head -1 | cut -d: -f1)
  match=$(grep -n '^  - MATCH,PROXY$' "$y" | head -1 | cut -d: -f1)
  if [ -z "$ipq" ] || [ -z "$quic" ] || [ -z "$goog" ] || [ -z "$priv" ] || [ -z "$match" ] ||      [ "$ipq" -ge "$quic" ] || [ "$quic" -ge "$goog" ] || [ "$goog" -ge "$priv" ] || [ "$priv" -ge "$match" ]; then
    bad "$l: 规则 6 级顺位不对"; return
  fi
  [ "$miss" = 0 ] && ok "$l: 定版红线（DNS/TUN/sniffer/NCSI/规则顺位）" || bad "$l: 定版红线字段缺失"
}
export PATH="$PATH:/usr/sbin:/sbin:/home/box/bin"
T=$(mktemp -d); trap 'rm -rf "$T"; [ -n "${SPID:-}" ] && kill "$SPID" 2>/dev/null' EXIT
SUDO=""; [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null && sudo -n true 2>/dev/null && SUDO="sudo -n"

echo "== shellcheck"
if command -v shellcheck >/dev/null; then
  if shellcheck -x -S warning deploy-skyline.sh deploy.sh gen-clients.sh verify-skyline.sh verify.sh lib/common.sh lib/ws.sh tools/*.sh scripts/*.sh >"$T/sc" 2>&1; then ok "shellcheck 全部通过"; else bad "shellcheck"; head -40 "$T/sc"; fi
  # 渲染出来的服务器端脚本也检查
  for t in warp-watchdog.sh cert-reload.sh renew-cert.sh skyline-cert-check.sh skyline-fq-tune.sh skyline-rps.sh skyline-route-monitor.sh; do shellcheck -s bash -S warning "templates/$t.tpl" >"$T/sc2" 2>&1 && ok "shellcheck templates/$t.tpl" || { bad "shellcheck templates/$t.tpl"; head -10 "$T/sc2"; }; done
else skip "shellcheck 未安装"; fi

echo "== 渲染矩阵 (deploy-skyline.sh --dry-run: 含 sing-box check 与 nft -c)"
i=0
while IFS='|' read -r name args; do
  i=$((i+1))
  # 一键新装默认=HY2+临时WS备用，REALITY opt-in；主栈矩阵另测显式REALITY；矩阵里没显式指定这些选项的行，加 --no-* 以保持“只测该选项”的语义
  case " $args " in *" --with-reality "*|*" --with-subscription "*) ;; *) args="$args --no-reality";; esac
  case " $args " in *" --hop-range "*) ;; *) args="$args --no-hop";; esac
  case " $args " in *" --fallback-port "*) ;; *) args="$args --no-fallback";; esac
  # shellcheck disable=SC2086
  if ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --render-dir "$T/r$i" $args >"$T/o$i" 2>&1; then ok "dry-run: $name"; else bad "dry-run: $name"; tail -8 "$T/o$i"; fi
done <<'M'
默认|--ssh-port 40022
指定域名+HY2端口|--ssh-port 40022 --domain skyline.example.com --hy2-port 8443
备用端口|--ssh-port 40022 --fallback-port 24443
静态SOCKS|--ssh-port 40022 --static-socks 198.51.100.7:1080:user:pass
订阅端点|--ssh-port 40022 --with-subscription
关闭22后|--ssh-port 40022 --close-ssh22
全部选项(不含REALITY)|--ssh-port 40022 --fallback-port 24443 --static-socks 198.51.100.7:1080 --with-subscription --close-ssh22 --hop-range 25000-29999 --masq string --access-log on
端口跳跃|--ssh-port 40022 --hop-range 25000-29999
REALITY|--ssh-port 40022 --with-reality --reality-dest addons.mozilla.org
跳跃+REALITY+备用+socks|--ssh-port 40022 --hop-range 25000-29999 --with-reality --fallback-port 24443 --static-socks 198.51.100.7:1080 --close-ssh22
伪装string|--ssh-port 40022 --masq string
伪装none+访问日志on|--ssh-port 40022 --masq none --access-log on
M
if command -v nft >/dev/null && { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ]; }; then
  for d in "$T"/r[0-9]*; do $SUDO nft -c -f "$d/etc/nftables.conf" >/dev/null 2>&1 && ok "nft -c $(basename "$d")" || bad "nft -c $(basename "$d")"; done
else skip "nft -c（需要 root/sudo 与 nft）"; fi
grep -q 'dport 22 ' "$T/r1/etc/nftables.conf" && ok "默认(过渡): nftables 同时放行 22" || bad "过渡态应放行 22"
grep -q 'dport 22 ' "$T/r6/etc/nftables.conf" && bad "--close-ssh22: 不应放行 22" || ok "--close-ssh22: nftables 不含 22"
grep -q '^Port 22$' "$T/r6/etc/ssh/sshd_config.d/10-skyline-port.conf" && bad "--close-ssh22: sshd drop-in 仍含 Port 22" || ok "--close-ssh22: sshd drop-in 不含 Port 22"
jq -e '[.inbounds[]|select(.type=="hysteria2")|.tag]==["hy2-in","hy2-fallback"]' "$T/r3/usr/local/etc/sing-box/config.json" >/dev/null && ok "备用端口: 两个 HY2 入站" || bad "备用端口渲染"
jq -e '([.outbounds[].tag]|index("static-socks")!=null) and ([.route.rules[]|select(.outbound=="static-socks")]|length==1)' "$T/r4/usr/local/etc/sing-box/config.json" >/dev/null && ok "静态SOCKS: 规则 + 出站齐全, 无 fallback" || bad "静态SOCKS 渲染"
# ---- 新功能断言（矩阵序号: 7=全部选项 8=跳跃 9=REALITY 10=跳跃+REALITY+备用+socks 11=string 12=none+日志on）----
X() { echo "$T/r$1/usr/local/etc/sing-box/config.json"; }
jq -e '([.inbounds[]|select(.type=="hysteria2")|.masquerade.type]|all(.=="proxy")) and ([.inbounds[]|select(.type=="hysteria2")|.masquerade.rewrite_host]|all(.==true))' "$(X 1)" >/dev/null && ok "默认: masquerade=proxy(HTTP/3 站点反代)" || bad "默认 masquerade"
jq -e '[.inbounds[]|select(.type=="hysteria2")|.masquerade.type]|all(.=="proxy")' "$(X 3)" >/dev/null && ok "备用端口: 两个 HY2 入站都有 masquerade" || bad "备用端口 masquerade 缺失"
jq -e '[.inbounds[]|select(.type=="hysteria2")|.masquerade.type]|all(.=="string")' "$(X 11)" >/dev/null && ok "--masq string" || bad "--masq string"
jq -e '[.inbounds[]|select(.type=="hysteria2")|has("masquerade")]|all(.==false)' "$(X 12)" >/dev/null && ok "--masq none: 无 masquerade" || bad "--masq none"
jq -e '.log.level=="warn" and (has("output")|not)' "$(X 1)" >/dev/null && ok "默认: 访问日志关闭" || bad "默认访问日志应关闭"
jq -e '.log.level=="info" and .log.output=="/var/log/skyline/box.log"' "$(X 12)" >/dev/null && ok "--access-log on 生效" || bad "--access-log on"
grep -q 'udp dport 25000-29999 counter redirect to :443' "$T/r8/etc/nftables.conf" && ok "跳跃: nft redirect 25000-29999→443" || bad "跳跃 nft 规则缺失"
grep -q 'redirect' "$T/r1/etc/nftables.conf" && bad "默认不应有 redirect" || ok "默认: 无端口跳跃规则"
grep -q 'delete table inet skyline_nat' "$T/r1/etc/nftables.conf" && ok "nft 每次先 delete skyline_nat（幂等/可关闭跳跃）" || bad "缺少 delete table inet skyline_nat"
# REALITY 写入主进程 skyline-box，与 HY2 共用同一份配置
SB9="$(X 9)"; SB10="$(X 10)"
[ -f "$SB9" ] && ok "主配置已渲染" || bad "缺主配置"
[ -f "$T/r9/etc/systemd/system/skyline-box.service" ] && ok "skyline-box.service 已渲染" || bad "缺 skyline-box.service"
[ -f "$T/r9/usr/local/etc/xray/reality.json" ] || [ -f "$T/r9/etc/systemd/system/xray@.service" ] || [ -f "$T/r9/etc/sing-box-reality/config.json" ] && bad "不应再渲染旧 REALITY 分进程文件" || ok "无旧分进程 REALITY 文件"
jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==0' "$(X 1)" >/dev/null && ok "默认: 无 REALITY 入站" || bad "默认不应含 REALITY"
jq -e '[.inbounds[]|select(.tag=="reality-in")|.type=="vless" and .listen=="::" and .listen_port==443 and .users[0].flow=="xtls-rprx-vision" and .tls.reality.enabled==true and .tls.reality.handshake.server_port==443]|all(.)' "$SB9" >/dev/null && ok "REALITY: 主进程 vless+reality+vision@443" || bad "REALITY 入站结构"
jq -e '.route.rules[0].action=="sniff" and .route.rules[1].ip_is_private==true and .route.rules[1].action=="reject" and .route.rules[1].no_drop==true and .route.final=="direct" and ([.outbounds[].tag]|index("direct")!=null) and ([.outbounds[].tag]|index("warp")!=null) and ([.outbounds[].tag]|index("warp-v6")!=null)' "$SB9" >/dev/null && ok "路由骨架: sniff / 私网 reject no_drop / final=direct / warp+warp-v6" || bad "路由骨架"
jq -e '[.route.rules[]|select(.outbound=="warp")|.domain_suffix[]?]|index("anthropic.com")!=null' "$SB9" >/dev/null && ok "Claude 默认走 warp" || bad "Claude 未走 warp"
jq -e '[.route.rules[]|select(.action=="reject" and .network=="udp" and .port==443 and .no_drop==true)]|length>=1' "$SB9" >/dev/null && ok "默认全局拒绝 UDP 443（no_drop）" || bad "缺全局 QUIC 拒绝"
jq -e '([.route.rules[]|select(.outbound=="static-socks")]|length==1) and (([.outbounds[].tag]|index("static-socks"))!=null)' "$SB10" >/dev/null && ok "组合: 继承 static-socks 规则与出站" || bad "static-socks"
if command -v sing-box >/dev/null; then
  for n in 1 3 4 7 9 10 11 12; do
    scripts/check-rendered-singbox.sh "$(X $n)" && ok "sing-box check: 矩阵 $n" || bad "sing-box check: 矩阵 $n"
  done
else skip "sing-box 未安装"; fi
grep -q 'skyline-box' templates/renew-cert.sh.tpl && grep -q 'skyline-sub' templates/renew-cert.sh.tpl && ! grep -q 'sb-reality' templates/renew-cert.sh.tpl && ok "renew-cert 模板按需停 skyline-box / skyline-sub" || bad "renew-cert 模板未更新"
grep -q '^ExecStart=/usr/local/bin/sing-box run -c /usr/local/etc/sing-box/config.json$' "$T/r9/etc/systemd/system/skyline-box.service" && grep -q '^User=xray$' "$T/r9/etc/systemd/system/skyline-box.service" && ok "skyline-box.service: ExecStart/User 正确" || bad "skyline-box.service 内容"
grep -q '^SINGBOX_TGZ_SHA256_AMD64=[0-9a-f]\{64\}$' config/versions.env && grep -q '^SINGBOX_BIN_SHA256_AMD64=[0-9a-f]\{64\}$' config/versions.env && ok "versions.env: sing-box 版本+sha256 已钉死" || bad "versions.env 缺 sing-box 钉死"
! grep -qE '^XRAY_VERSION=|^XRAY_ZIP_' config/versions.env && ok "versions.env: 已移除 Xray 版本钉死" || bad "versions.env 仍含 Xray 钉死"
jq -e '[.inbounds[]|select(.type=="hysteria2")|.listen_port]|sort==[443,24443]' "$(X 10)" >/dev/null && ok "组合: HY2 主入站+备用入站不变" || bad "组合 HY2 入站变化"
jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==1' "$(X 10)" >/dev/null && ok "组合: REALITY 与 HY2 同进程" || bad "组合缺 REALITY 入站"
[ -f "$T/r7/etc/systemd/system/skyline-sub.service" ] && jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==0' "$(X 7)" >/dev/null && ok "订阅端点与 REALITY 不同时渲染" || bad "订阅/REALITY 互斥渲染"
# REALITY+订阅必须被拒绝
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --with-reality --with-subscription --render-dir "$T/x" >/dev/null 2>&1 && bad "REALITY+订阅应被拒绝" || ok "REALITY 与订阅端点互斥(拒绝)"
# 跳跃段与已用端口冲突必须被拒绝
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --hop-range 20000-30000 --fallback-port 24443 --render-dir "$T/x" >/dev/null 2>&1 && bad "跳跃段覆盖 24443 应被拒绝" || ok "跳跃段覆盖已用端口被拒绝"
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 27000 --hop-range 25000-29999 --render-dir "$T/x" >/dev/null 2>&1 && bad "跳跃段覆盖 SSH 端口应被拒绝" || ok "跳跃段覆盖 SSH 端口被拒绝"
# AI IP 兜底
printf '198.51.100.1/32\n2001:db8::1/128\n' > "$T/aiips.txt"
AI_IPS_FILE="$T/aiips.txt" ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --ai-ip-rules --render-dir "$T/ai" >/dev/null 2>&1
jq -e '([.route.rules[]|select((.ip_cidr!=null) and .network=="udp" and .action=="reject")]|length==1) and ([.route.rules[]|select((.ip_cidr!=null) and .network=="tcp" and .outbound=="warp")]|length==1)' "$T/ai/usr/local/etc/sing-box/config.json" >/dev/null && ok "AI IP 兜底: UDP→reject + TCP→warp" || bad "AI IP 规则"
jq -e '[.route.rules[]|select(.outbound=="warp")|.domain_suffix[]?]|index("anthropic.com")!=null' "$T/ai/usr/local/etc/sing-box/config.json" >/dev/null && ok "AI IP 兜底: Claude 域名规则仍在" || bad "AI IP 规则结构"
# sshd 加固 / sysctl / 自动更新
grep -q '^AllowTcpForwarding no' "$T/r1/etc/ssh/sshd_config.d/20-skyline-hardening.conf" && grep -q '^MaxAuthTries 3' "$T/r1/etc/ssh/sshd_config.d/20-skyline-hardening.conf" && ok "sshd 加固 drop-in" || bad "sshd 加固 drop-in"
# --key-only：渲染、默认不渲染、安全闸、持久化
[ ! -e "$T/r1/etc/ssh/sshd_config.d/05-key-only.conf" ] && ok "默认不渲染 05-key-only.conf（不动密码登录）" || bad "默认不应渲染 05-key-only.conf"
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-hop --no-fallback --key-only --render-dir "$T/ko" >/dev/null 2>&1
KO="$T/ko/etc/ssh/sshd_config.d/05-key-only.conf"
[ -f "$KO" ] && grep -qx 'PasswordAuthentication no' "$KO" && grep -qx 'KbdInteractiveAuthentication no' "$KO" && grep -qx 'PermitRootLogin prohibit-password' "$KO" && ok "--key-only 渲染 05-key-only.conf" || bad "--key-only 渲染"
grep -qE 'key-only|KEY_ONLY' lib/common.sh && grep -qE '^STATE_VARS=.* KEY_ONLY( |")' lib/common.sh && ok "KEY_ONLY 在 STATE_VARS（state.env 持久化）" || bad "KEY_ONLY 未持久化"
( . lib/common.sh
  AUTH_KEYS="$T/ak"; : > "$AUTH_KEYS"; keyonly_guard && exit 1
  printf '# only a comment\n\n' > "$AUTH_KEYS"; keyonly_guard && exit 2
  echo 'ssh-ed25519 short x' > "$AUTH_KEYS"; keyonly_guard && exit 3
  ssh-keygen -q -t ed25519 -N '' -f "$T/gk" && cp "$T/gk.pub" "$AUTH_KEYS"; keyonly_guard || exit 4
  AUTH_KEYS="$T/nonexistent"; keyonly_guard && exit 5
  exit 0 ) && ok "--key-only 安全闸: 空/注释/无效/缺失 authorized_keys 拒绝，有效公钥放行" || bad "--key-only 安全闸 (exit $?)"
grep -q 'systemd-run' deploy-skyline.sh && grep -q 'KEYONLY_UNIT.timer' deploy-skyline.sh && grep -q 'keyonly_fail' deploy-skyline.sh && ok "--key-only: 自动回滚定时器 + 失败回滚路径存在" || bad "--key-only 回滚路径缺失"
# rotate-secrets：密钥再生逻辑（每次不同、长度合法）与脚本结构
( . lib/common.sh
  unset REALITY_UUID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID; reality_keygen; a="$REALITY_UUID$REALITY_PRIVATE_KEY$REALITY_SHORT_ID"
  unset REALITY_UUID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID; reality_keygen; b="$REALITY_UUID$REALITY_PRIVATE_KEY$REALITY_SHORT_ID"
  [ "$a" != "$b" ] && [ ${#REALITY_PRIVATE_KEY} -eq 43 ] && [ ${#REALITY_PUBLIC_KEY} -eq 43 ] && [ ${#REALITY_SHORT_ID} -eq 16 ] ) && ok "rotate-secrets: 新 UUID/x25519/shortId 每次不同且格式合法" || bad "rotate-secrets 密钥再生"
grep -q 'unset REALITY_UUID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID' tools/rotate-secrets.sh && grep -q 'restore_from "\$BK"' tools/rotate-secrets.sh && grep -q -- '--rollback' tools/rotate-secrets.sh && ok "rotate-secrets: 备份+失败回滚+--rollback 存在" || bad "rotate-secrets 结构"
grep -q 'rmem_max=16777216' "$T/r1/etc/sysctl.d/99-skyline-net.conf" && ok "sysctl UDP 缓冲文件" || bad "sysctl 文件"
grep -q 'cloudflare-warp' "$T/r1/etc/apt/apt.conf.d/52skyline-unattended" && grep -q 'Automatic-Reboot "false"' "$T/r1/etc/apt/apt.conf.d/52skyline-unattended" && ok "unattended-upgrades: 仅安全+不重启+排除 warp" || bad "unattended-upgrades 配置"
# 额外放行端口 (--extra-tcp-ports / --extra-udp-ports)：渲染、持久化变量、非法值拒绝
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-fallback --extra-tcp-ports 9527,8080 --extra-udp-ports 9527 --render-dir "$T/xp" >/dev/null 2>&1
XN="$T/xp/etc/nftables.conf"
grep -q 'tcp dport 9527 ct state new accept' "$XN" && grep -q 'tcp dport 8080 ct state new accept' "$XN" && grep -q 'udp dport 9527 accept' "$XN" && ok "额外端口: nft 渲染 TCP 9527,8080 + UDP 9527" || bad "额外端口 nft 渲染"
grep -q 'tcp dport 9527' "$T/r1/etc/nftables.conf" && bad "默认不应有额外端口规则" || ok "默认: 无额外端口规则"
grep -qE '^STATE_VARS=.* EXTRA_TCP_PORTS EXTRA_UDP_PORTS( |")' lib/common.sh && ok "EXTRA_*_PORTS 在 STATE_VARS（重跑保持）" || bad "EXTRA_*_PORTS 未持久化"
for bad_args in "--extra-tcp-ports abc" "--extra-udp-ports 70000" "--extra-tcp-ports 40022" "--hop-range 25000-29999 --extra-udp-ports 26000"; do
  # shellcheck disable=SC2086
  ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-fallback $bad_args --render-dir "$T/x" >/dev/null 2>&1 && bad "应被拒绝: $bad_args" || ok "额外端口校验拒绝: $bad_args"
done
# REALITY 换端口 (--reality-port)：sing-box 监听新端口、回源仍 443、nft 额外放行新端口且 443/tcp 保留；非法值拒绝
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-fallback --with-reality --reality-port 8443 --extra-tcp-ports 9527 --render-dir "$T/rp" >"$T/orp" 2>&1 && ok "dry-run: --reality-port 8443" || { bad "dry-run: --reality-port 8443"; tail -5 "$T/orp"; }
jq -e '[.inbounds[]|select(.tag=="reality-in")|.listen_port==8443 and .tls.reality.handshake.server_port==443]|all(.)' "$T/rp/usr/local/etc/sing-box/config.json" >/dev/null && ok "REALITY 端口: 主进程监听 8443，回源目标仍 :443" || bad "REALITY 端口: sing-box 配置"
grep -q 'tcp dport 8443 ct state new accept comment "reality (REALITY_PORT)"' "$T/rp/etc/nftables.conf" && grep -q 'tcp dport 443 accept' "$T/rp/etc/nftables.conf" && ok "REALITY 端口: nft 放行 TCP 8443，443/tcp 保留(证书)" || bad "REALITY 端口: nft"
grep -q 'REALITY_PORT' "$T/r9/etc/nftables.conf" && bad "默认 REALITY(443) 不应有额外 REALITY_PORT 规则" || ok "默认 REALITY 443: 无额外 nft 规则"
grep -qE '^STATE_VARS=.* REALITY_PORT( |")' lib/common.sh && ok "REALITY_PORT 在 STATE_VARS（重跑保持）" || bad "REALITY_PORT 未持久化"
if command -v nft >/dev/null && { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ]; }; then $SUDO nft -c -f "$T/rp/etc/nftables.conf" >/dev/null 2>&1 && ok "nft -c: --reality-port 渲染" || bad "nft -c: --reality-port 渲染"; fi
for bad_args in "--reality-port abc" "--reality-port 40022" "--reality-port 40000" "--reality-port 9527 --extra-tcp-ports 9527" "--reality-port 443 --with-subscription"; do
  # shellcheck disable=SC2086
  ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-fallback --with-reality $bad_args --render-dir "$T/x" >/dev/null 2>&1 && bad "应被拒绝: $bad_args" || ok "REALITY 端口校验拒绝: $bad_args"
done
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-fallback --with-reality --reality-port 8443 --with-subscription --render-dir "$T/rps" >/dev/null 2>&1 && [ -f "$T/rps/etc/systemd/system/skyline-sub.service" ] && jq -e '[.inbounds[]|select(.tag=="reality-in")|.listen_port==8443]|all(.)' "$T/rps/usr/local/etc/sing-box/config.json" >/dev/null && ok "REALITY 在 8443 时可与订阅端点(443)共存" || bad "REALITY 8443 + 订阅 应允许"
# ---- 一键新装默认(REALITY关闭)：./deploy-skyline.sh --ssh-port N 不带任何其它开关 ----
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/full" >"$T/ofull" 2>&1 && ok "dry-run: 一键默认(全栈)" || { bad "dry-run: 一键默认(全栈)"; tail -8 "$T/ofull"; }
FX="$T/full/usr/local/etc/sing-box/config.json"
jq -e '[.inbounds[]|select(.type=="hysteria2")|.listen_port]|sort==[443,24443]' "$FX" >/dev/null && ok "一键默认: HY2 UDP 443 + 24443" || bad "一键默认: HY2 端口"
jq -e '[.inbounds[]|select(.type=="hysteria2")|.masquerade.type]|all(.=="proxy")' "$FX" >/dev/null && ok "一键默认: masquerade=proxy" || bad "一键默认: masquerade"
jq -e '[.inbounds[]|select(.tag=="ws-backup")]|length==1' "$FX" >/dev/null && ok "一键默认: 主进程含回环 VLESS+WS 入站" || bad "一键默认: 缺 WS 入站"
grep -q 'udp dport 25000-29999 counter redirect to :443' "$T/full/etc/nftables.conf" && ok "一键默认: 端口跳跃 25000-29999→443" || bad "一键默认: 端口跳跃"
jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==0' "$FX" >/dev/null && [ ! -f "$T/full/etc/systemd/system/sb-reality.service" ] && ok "新装默认不部署 REALITY" || bad "新装 REALITY 应 opt-in"
jq -e '[.route.rules[]|select(.outbound=="warp")|.domain_suffix[]?]|index("anthropic.com")!=null' "$FX" >/dev/null && ok "默认 Claude→WARP" || bad "默认 Claude 路由"
# 只给 --with-subscription：REALITY 自动关闭而不是报冲突
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --with-subscription --render-dir "$T/fsub" >/dev/null 2>&1 && jq -e '[.inbounds[]|select(.tag=="reality-in")]|length==0' "$T/fsub/usr/local/etc/sing-box/config.json" >/dev/null && [ -f "$T/fsub/etc/systemd/system/skyline-sub.service" ] && ok "--with-subscription 单独使用: REALITY 自动关闭" || bad "--with-subscription 应自动关闭 REALITY"
# 显式 --no-* 生效
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-hop --no-fallback --ws-backup off --render-dir "$T/fno" >/dev/null 2>&1 && jq -e '([.inbounds[]|select(.tag=="reality-in")]|length==0) and ([.inbounds[]|select(.type=="hysteria2")|.listen_port]==[443])' "$T/fno/usr/local/etc/sing-box/config.json" >/dev/null && ! grep -q redirect "$T/fno/etc/nftables.conf" && ok "--no-reality/--no-hop/--no-fallback/--ws-backup off 生效" || bad "--no-* 开关"
# 随机 SSH 端口不落在跳跃段
okr=1; for _ in $(seq 1 30); do p=$(HOP_RANGE=25000-29999 bash -c '. ./lib/common.sh; pick_random_ssh_port' 2>/dev/null); [ "${p:-0}" -ge 25000 ] && [ "${p:-0}" -le 29999 ] && okr=0; done; [ $okr = 1 ] && ok "随机 SSH 端口避开跳跃段" || bad "随机 SSH 端口落进跳跃段"
# ---- 出口参数：旧 --google-via-warp 映射为送中机方案 B；默认 Google 为 direct ----
./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --with-reality --google-via-warp --ipv4-only-direct on --render-dir "$T/gw" >"$T/ogw" 2>&1 && ok "dry-run: --google-via-warp(全栈)" || { bad "dry-run: --google-via-warp"; tail -8 "$T/ogw"; }
GX="$T/gw/usr/local/etc/sing-box/config.json"
GL() { grep -vE '^\s*(#|$)' config/google-domains.txt | sed 's/[[:space:]]*#.*$//; s/[[:space:]]//g'; }
[ "$(GL | sort | uniq -d | wc -l)" = 0 ] && ok "google-domains.txt 无重复" || bad "google-domains.txt 有重复"
GL | grep -qxE 'google\.com|googleapis\.com|gstatic\.com|googleusercontent\.com|gvt1\.com|youtube\.com|android\.com|gmail\.com|google\.com\.hk' && [ "$(GL | grep -cxE 'google\.com|googleapis\.com|gstatic\.com|googleusercontent\.com|gvt1\.com|youtube\.com|android\.com|gmail\.com|google\.com\.hk')" = 9 ] && ok "google-domains.txt 含核心域名(google.com/googleapis/gstatic/gvt1/youtube/android/gmail/google.com.hk…)" || bad "google-domains.txt 缺核心域名"
jq -e '([.route.rules[]|select(.outbound=="warp-v6" and ((.domain_suffix // [])|index("google.com")))]|length>=1) and ([.route.rules[]|select(.action=="resolve" and .strategy=="prefer_ipv6" and ((.domain_suffix // [])|index("google.com")))]|length>=1) and ([.route.rules[]|select(.outbound=="warp-v6" and ((.domain_suffix // [])|index("gemini.google.com")))]|length>=1) and .route.final=="direct"' "$GX" >/dev/null && ok "--google-via-warp: 映射为 Google/Gemini → warp-v6（prefer_ipv6）" || bad "--google-via-warp: 出口规则"
jq -e '([.outbounds[].tag]|index("warp")!=null) and ([.outbounds[].tag]|index("warp-v6")!=null) and ([.outbounds[].tag]|index("direct")!=null)' "$GX" >/dev/null && ok "--google-via-warp: 含 warp / warp-v6 / direct 出站" || bad "--google-via-warp: 出站变化"
scripts/check-rendered-singbox.sh "$GX" && ok "--google-via-warp: sing-box check" || bad "--google-via-warp: sing-box check"
grep -qE '^STATE_VARS=.* GOOGLE_EXIT( |")' lib/common.sh && grep -qE '^STATE_VARS=.* GEMINI_EXIT( |")' lib/common.sh && ok "GEMINI_EXIT / GOOGLE_EXIT 在 STATE_VARS（重跑保持）" || bad "新出口参数未持久化"
! jq -e '[.route.rules[]|select(.outbound=="warp-v6" or .outbound=="warp")|.domain_suffix[]?]|index("google.com")' "$FX" >/dev/null && ok "默认(未开送中出口): Google 不走 WARP" || bad "默认不应把 Google 送进 WARP"
FIXWS="HY2_PASSWORD=fixedfixedfixedfixed WS_UUID=00000000-0000-4000-8000-000000000001 WS_PATH=/idempath12"
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --render-dir "$T/gw0" >/dev/null 2>&1
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-google-via-warp --render-dir "$T/gw1" >/dev/null 2>&1
diff -r "$T/gw0" "$T/gw1" >/dev/null && ok "--no-google-via-warp = 默认渲染（逐字节一致）" || bad "--no-google-via-warp 渲染与默认不同"
GOOGLE_VIA_WARP=2 ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/x" >/dev/null 2>&1 && bad "GOOGLE_VIA_WARP=2 应被拒绝" || ok "GOOGLE_VIA_WARP 非 0|1 被拒绝"
# ---- 调优开关：--stream-tune / --tcp-tune / --rithmic-pin（后者仅影响客户端；服务端始终钉死 Rithmic）----
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --with-reality --google-via-warp --stream-tune --tcp-tune --rithmic-pin --ipv4-only-direct on --render-dir "$T/st" >"$T/ost" 2>&1 && ok "dry-run: 三项全开(+google-via-warp)" || { bad "dry-run: 三项全开"; tail -8 "$T/ost"; }
SX="$T/st/usr/local/etc/sing-box/config.json"
C1=$(grep -vE '^\s*(#|$)' config/direct-pin-cidrs.txt | sed 's/[[:space:]]*#.*$//' | head -1)
jq -e --arg c1 "$C1" '([.outbounds[]|select(.tag=="direct")|.tcp_keep_alive]==["30s"]) and ([.inbounds[]|select(.tag=="reality-in")|.tcp_keep_alive]==["60s"]) and .route.rules[0].action=="sniff" and .route.rules[1].ip_is_private==true and ([.route.rules[]|select(.outbound=="direct" and ((.domain_suffix // [])|index("rithmic.com")))]|length>=1) and ([.route.rules[]|select(.outbound=="direct" and ((.ip_cidr // [])|index($c1)))]|length>=1)' "$SX" >/dev/null && ok "三项全开: keepalive + Rithmic/ATAS 钉死 direct（sniff/私网之后）" || bad "三项全开: 路由/保活"
scripts/check-rendered-singbox.sh "$SX" && ok "三项全开: sing-box check" || bad "三项全开: sing-box check"
for v in STREAM_TUNE TCP_TUNE RITHMIC_PIN; do grep -qE "^STATE_VARS=.* $v( |\")" lib/common.sh && ok "$v 在 STATE_VARS（重跑保持）" || bad "$v 未持久化"; done
TF="$T/st/etc/sysctl.d/99-skyline-tcp.conf"
grep -q '^net.ipv4.tcp_slow_start_after_idle=0' "$TF" && grep -q '^net.ipv4.tcp_mtu_probing=1' "$TF" && grep -q '^net.ipv4.tcp_keepalive_time=300' "$TF" && ! grep -q 'tcp_' "$T/st/etc/sysctl.d/99-skyline-net.conf" && ok "--tcp-tune: TCP 调优只在独立的 99-skyline-tcp.conf（99-skyline-net.conf 不含）" || bad "--tcp-tune: sysctl 文件"
# 单独开某一项不带出其它项
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --stream-tune --render-dir "$T/sto" >/dev/null 2>&1
jq -e '([.outbounds[]|select(.tag=="direct")|.tcp_keep_alive]==["30s"])' "$T/sto/usr/local/etc/sing-box/config.json" >/dev/null && [ ! -e "$T/sto/etc/sysctl.d/99-skyline-tcp.conf" ] && ok "只开 --stream-tune：有 keepalive、无 TCP sysctl" || bad "--stream-tune 带出了其它项"
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --rithmic-pin --render-dir "$T/rpo" >/dev/null 2>&1
jq -e '([.outbounds[]|select(.tag=="direct")|has("tcp_keep_alive")]==[false]) and ([.route.rules[]|select(.outbound=="direct")|.domain_suffix[]?]|index("rithmic.com")!=null)' "$T/rpo/usr/local/etc/sing-box/config.json" >/dev/null && [ ! -e "$T/rpo/etc/sysctl.d/99-skyline-tcp.conf" ] && ok "只开 --rithmic-pin：服务端有 Rithmic 钉死、无 keepalive/sysctl" || bad "--rithmic-pin 带出了其它项"
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --tcp-tune --render-dir "$T/tto" >/dev/null 2>&1
[ "$(diff -r "$T/gw0" "$T/tto" 2>&1)" = "Only in $T/tto/etc/sysctl.d: 99-skyline-tcp.conf" ] && ok "只开 --tcp-tune：与默认相比只多 99-skyline-tcp.conf" || bad "--tcp-tune 改动了其它文件"
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-stream-tune --no-tcp-tune --no-rithmic-pin --render-dir "$T/st0" >/dev/null 2>&1
diff -r "$T/gw0" "$T/st0" >/dev/null && ok "--no-stream-tune --no-tcp-tune --no-rithmic-pin = 默认渲染（逐字节一致）" || bad "关闭三项的渲染与默认不同"
for v in STREAM_TUNE TCP_TUNE RITHMIC_PIN; do env "$v=2" ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/x" >/dev/null 2>&1 && bad "$v=2 应被拒绝" || ok "$v 非 0|1 被拒绝"; done
# 旧版 state.env（STREAM_TUNE=1，无 RITHMIC_PIN/TCP_TUNE 键）= 三项全开（已部署机器行为不变）；显式 --no-rithmic-pin 优先
mkdir -p "$T/leg"; printf 'STREAM_TUNE=1\n' > "$T/leg/state.env"
SKYLINE_DIR_DRY="$T/leg" HY2_PASSWORD=fixedfixedfixedfixed ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-fallback --no-hop --ws-backup off --render-dir "$T/legr" >/dev/null 2>&1
HY2_PASSWORD=fixedfixedfixedfixed ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-fallback --no-hop --ws-backup off --stream-tune --tcp-tune --rithmic-pin --render-dir "$T/allr" >/dev/null 2>&1
diff -r "$T/legr" "$T/allr" >/dev/null && ok "旧版 state.env(STREAM_TUNE=1) 迁移 = 三项全开（逐字节一致）" || bad "旧版 state 迁移渲染不同"
printf 'STREAM_TUNE=1\n' > "$T/leg/state.env"
SKYLINE_DIR_DRY="$T/leg" HY2_PASSWORD=fixedfixedfixedfixed ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-rithmic-pin --render-dir "$T/legn" >/dev/null 2>&1
jq -e '[.route.rules[]|select(.outbound=="direct")|.domain_suffix[]?]|index("rithmic.com")!=null' "$T/legn/usr/local/etc/sing-box/config.json" >/dev/null && ok "服务端始终钉死 Rithmic（--no-rithmic-pin 只影响客户端）" || bad "Rithmic 服务端直出缺失"
# 全面切换 sing-box 1.14.4 后，不再与历史 Xray 渲染树做逐字节对比。
skip "已不再与 Xray 历史基线逐字节对比（架构已切换）"
bash -n tools/apply-stream-tune.sh && ok "tools/apply-stream-tune.sh 语法" || bad "tools/apply-stream-tune.sh 语法"
grep -q -- '--disable' tools/apply-stream-tune.sh && grep -q 'tcp_tune_remove' tools/apply-stream-tune.sh && ok "apply-stream-tune.sh 提供 --disable（含 TCP sysctl 恢复）" || bad "apply-stream-tune.sh 缺 --disable"
# 幂等：同参数渲染两次必须字节一致（HY2 密码固定）
for k in 1 2; do HY2_PASSWORD=fixedfixedfixedfixed WS_UUID=00000000-0000-4000-8000-000000000001 WS_PATH=/idempath12 ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --render-dir "$T/idem$k" >/dev/null 2>&1; done
diff -r "$T/idem1" "$T/idem2" >/dev/null && ok "渲染幂等（同参数两次输出一致）" || bad "渲染不幂等"
# 模板里不应出现未替换占位符
grep -rl '@@[A-Z_]*@@' "$T"/r*/ 2>/dev/null | grep -q . && bad "渲染结果仍含 @@占位符@@" || ok "无残留占位符"

echo "== sing-box 出口参数矩阵"
. scripts/test-singbox-route.sh

echo "== 调优/冷备/监测选项（tuning-research 2026-10：fq / BBR / 随机跳跃间隔 / REALITY 备用 / Salamander 冷备 / 回程监测）"
DR() { HY2_PASSWORD=fixedfixedfixedfixed ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --hop-range 25000-29999 "$@"; }
TA="$T/tun"; DR --fq-flow-limit 1000 --salamander-port 20443 --route-monitor --monitor-targets 198.51.100.1,198.51.100.2 --reality-dest-backup www.example.com --hop-interval 20-60 --render-dir "$TA" >"$T/tun.o" 2>&1 && ok "dry-run: 全部新选项（含 Salamander 准备状态）" || { bad "dry-run: 全部新选项"; tail -8 "$T/tun.o"; }
grep -q 'sing-box check OK' "$T/tun.o" && ok "dry-run 对主配置跑了 sing-box check" || skip "sing-box 未安装或未输出 check OK"
for f in usr/local/sbin/skyline-fq-tune.sh etc/systemd/system/skyline-fq-tune.service usr/local/sbin/skyline-route-monitor.sh etc/systemd/system/skyline-route-monitor.service etc/systemd/system/skyline-route-monitor.timer; do
  [ -f "$TA/$f" ] && ok "渲染: $f" || bad "缺少渲染: $f"
done
for f in skyline-fq-tune.service skyline-route-monitor.timer; do [ -e "$T/r1/etc/systemd/system/$f" ] && bad "默认不应渲染 $f" || ok "默认: 无 $f（新选项默认关闭）"; done
grep -q '^LIMIT=1000$' "$TA/usr/local/sbin/skyline-fq-tune.sh" && grep -q '^ExecStop=/usr/local/sbin/skyline-fq-tune.sh reset$' "$TA/etc/systemd/system/skyline-fq-tune.service" && grep -q '^After=network-online.target' "$TA/etc/systemd/system/skyline-fq-tune.service" && ok "fq: LIMIT=1000、After=network-online、ExecStop 恢复 100" || bad "fq 渲染内容"
SJ="$TA/usr/local/etc/sing-box/config.json"
jq -e '[.inbounds[]|select(.tag=="hy2-salamander")]|length==0' "$SJ" >/dev/null && ok "Salamander 准备状态 (SALAMANDER_ENABLE=0): 主配置不渲染 hy2-salamander 入站" || bad "SALAMANDER_ENABLE=0 时不应写入入站"
[ ! -e "$TA/etc/systemd/system/xray-salamander.service" ] && ok "不再渲染独立 xray-salamander 服务" || bad "仍渲染了 xray-salamander.service"
grep -q 'dport 20443' "$TA/etc/nftables.conf" && bad "SALAMANDER_ENABLE=0 时 nft 不应放行 20443" || ok "冷备默认: nft 不放行 UDP 20443"
DR --salamander-port 20443 --salamander-enable --render-dir "$T/tun_sal" >"$T/tun_sal.o" 2>&1 && grep -q 'udp dport 20443 accept' "$T/tun_sal/etc/nftables.conf" && ok "--salamander-enable: nft 放行 UDP 20443" || bad "--salamander-enable nft"
jq -e '[.inbounds[]|select(.tag=="hy2-salamander")|.listen_port==20443 and .obfs.type=="salamander" and (.obfs.password|length==40)]|all(.)' "$T/tun_sal/usr/local/etc/sing-box/config.json" >/dev/null && ok "启用状态 (SALAMANDER_ENABLE=1): 主配置含 hy2-salamander@20443 + obfs salamander" || bad "Salamander 入站"
jq -e '[.inbounds[]|select(.tag=="hy2-in")|has("obfs")]|all(.==false)' "$T/tun_sal/usr/local/etc/sing-box/config.json" >/dev/null && ok "主 HY2 入站不含 salamander 混淆" || bad "主 HY2 被加了混淆"
diff <(grep -v 'dport 20443' "$T/tun_sal/etc/nftables.conf") "$TA/etc/nftables.conf" >/dev/null && ok "启用冷备只多出一条 nft 规则（SSH 等其余规则不变）" || bad "启用冷备改动了其它 nft 规则"
grep -q 'cmp -s "\$T/sb.json" "\$SC"' tools/salamander.sh && ok "salamander.sh: 配置未变跳过重启 (cmp -s)" || bad "salamander.sh 缺少 cmp -s 跳过重启逻辑"
grep -q '^OnCalendar=\*-\*-\* 21:00:00 Asia/Shanghai$' "$TA/etc/systemd/system/skyline-route-monitor.timer" && grep -q '^TARGETS="198.51.100.1 198.51.100.2"$' "$TA/usr/local/sbin/skyline-route-monitor.sh" && grep -q '^KEEP=30$' "$TA/usr/local/sbin/skyline-route-monitor.sh" && ok "回程监测: 21:00 北京时间、目标、保留 30 天" || bad "回程监测渲染"
grep -q '^Nice=10' "$TA/etc/systemd/system/skyline-route-monitor.service" && grep -q 'IOSchedulingClass=idle' "$TA/etc/systemd/system/skyline-route-monitor.service" && ok "回程监测: 低优先级（Nice 10 + idle IO）" || bad "回程监测优先级"
grep -q '^NEXTTRACE_BIN_SHA256_AMD64=[0-9a-f]\{64\}$' config/versions.env && grep -q '^NEXTTRACE_URL_AMD64=https://github.com/nxtrace/NTrace-core/releases/download/v' config/versions.env && ok "versions.env: nexttrace 官方 release + sha256 钉死" || bad "versions.env 缺 nexttrace 钉死"
while IFS='|' read -r name args; do
  # shellcheck disable=SC2086
  DR $args --render-dir "$T/neg" >/dev/null 2>&1 && bad "应拒绝: $name" || ok "拒绝非法参数: $name"
done <<'N'
fq flow_limit 50|--fq-flow-limit 50
跳跃间隔 3 秒|--hop-interval 3
跳跃间隔反向区间|--hop-interval 60-20
Salamander 端口 = HY2 端口|--salamander-port 443
Salamander 端口落在跳跃段|--salamander-port 26000
Salamander 端口 = SSH|--salamander-port 40022
启用冷备但没端口|--salamander-enable
回程监测没目标|--route-monitor
监测日历含非法字符|--route-monitor --monitor-targets 198.51.100.1 --monitor-calendar daily;reboot
REALITY 备用 = 主目标|--reality-dest-backup addons.mozilla.org
带宽负数|--up-mbps -1
N
# fq 统计汇总：单队列网卡（根 fq、无 mq）且 flows_plimit 为 0 时 iproute2 不打印该字段，也必须显示 fq 行与 flows_plimit 0
fqs1=$(printf '%s\n' 'qdisc fq 0: root refcnt 2 limit 10000p flow_limit 100p buckets 1024 orphan_mask 1023 quantum 3028b initial_quantum 15140b' ' Sent 1 bytes 1 pkt (dropped 0, overlimits 0 requeues 0)' '  flows 4 (inactive 4 throttled 0)' | bash -c '. ./lib/common.sh; fq_qdisc_summary')
[ "$(grep -c . <<<"$fqs1")" = 1 ] && grep -q 'qdisc fq 0: root .*flow_limit 100p.*| flows_plimit 0$' <<<"$fqs1" && ok "fq 汇总: 根 fq、无 flows_plimit 字段 → 显示 flows_plimit 0" || { bad "fq 汇总: 根 fq"; echo "$fqs1"; }
fqs2=$(printf '%s\n' 'qdisc mq 1: root' ' Sent 1 bytes 1 pkt' 'qdisc fq 8001: parent 1:1 limit 10000p flow_limit 1000p' '  flows 2 (inactive 2 throttled 0)' '  gc 0 highprio 0 throttled 0 flows_plimit 7' 'qdisc fq 8002: parent 1:2 limit 10000p flow_limit 1000p' | bash -c '. ./lib/common.sh; fq_qdisc_summary')
[ "$(grep -c . <<<"$fqs2")" = 3 ] && grep -q '^   qdisc mq 1: root' <<<"$fqs2" && grep -q '8001: parent 1:1 .*| flows_plimit 7$' <<<"$fqs2" && grep -q '8002: parent 1:2 .*| flows_plimit 0$' <<<"$fqs2" && ok "fq 汇总: mq + 多个 fq 子队列（有/无 flows_plimit）" || { bad "fq 汇总: mq 子队列"; echo "$fqs2"; }
# 单元启用状态：disabled 只显示 disabled（不能再追加“未安装”），not-found/空 显示“未安装”
ues=$(bash -c '. ./lib/common.sh; systemctl(){ echo "$SC_OUT"; return 1; }; for SC_OUT in disabled not-found "" enabled; do unit_enabled_state x; done' | tr '\n' ' ')
[ "$ues" = "disabled 未安装 未安装 enabled " ] && ok "unit_enabled_state: disabled / not-found / 空 / enabled" || bad "unit_enabled_state: '$ues'"
for t in apply-fq-tune salamander switch-reality-dest route-monitor; do bash -n "tools/$t.sh" && "tools/$t.sh" --help >/dev/null 2>&1 && ok "tools/$t.sh 语法 + --help" || bad "tools/$t.sh"; done
grep -q 'ssh_ok' tools/salamander.sh && grep -q 'nft -c -f' tools/salamander.sh && grep -q '与工具包渲染不一致' tools/salamander.sh && ok "salamander.sh: nft 漂移保护 + nft -c + SSH 规则复查 + 回滚" || bad "salamander.sh 安全检查缺失"
grep -q -- '--yes' tools/switch-reality-dest.sh && grep -q 'X25519' tools/switch-reality-dest.sh && grep -q 'Cloudflare' tools/switch-reality-dest.sh && ok "switch-reality-dest.sh: --yes 才切换；检查 X25519/非 CF" || bad "switch-reality-dest.sh 检查缺失"

echo "== gen-clients + mihomo -t"
HY2_PASSWORD=TESTPASSWORD123 SKYLINE_DIR="$T/nostate" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl" >"$T/gc" 2>&1 && ok "gen-clients 运行" || { bad "gen-clients"; cat "$T/gc"; }
grep -q 'mihomo -t 校验通过' "$T/gc" && ok "mihomo -t 校验通过" || skip "mihomo 未安装/未校验"
jq -e '.outbounds[0].type=="hysteria2"' "$T/cl/singbox.json" >/dev/null && ok "singbox.json: outbounds[0].type=hysteria2" || bad "singbox.json 结构"
grep -q '^hysteria2://TESTPASSWORD123@203.0.113.10:443/' "$T/cl/hy2.txt" && ok "hy2 链接格式" || bad "hy2 链接格式"
[ "$(base64 -d "$T/cl/hy2.b64")" = "$(cat "$T/cl/hy2.txt")" ] && ok "hy2.b64 解码一致" || bad "hy2.b64"
grep -q 'name: PROXY' "$T/cl/openclash.yaml" && grep -q 'MATCH,PROXY' "$T/cl/openclash.yaml" && ok "yaml: 组名 PROXY + MATCH,PROXY" || bad "yaml 组名/兜底规则"
grep -q '^  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT$' "$T/cl/openclash.yaml" && ok "yaml: 全局禁 UDP 443 QUIC" || bad "yaml 缺全局禁 QUIC"
! grep -qE '^\s+(up|down):' "$T/cl/openclash.yaml" && jq -e 'all(.outbounds[]; has("up_mbps")|not)' "$T/cl/singbox.json" >/dev/null && ok "默认带宽 0/0：不写 up/down（客户端 BBR）" || bad "默认带宽应为 0/0（BBR）"
assert_mihomo_redlines "$T/cl/openclash.yaml" "默认 yaml"

echo "== gen-clients: 跳跃 + REALITY 附加节点"
# shellcheck disable=SC2034
( export SKYLINE_DIR="$T/k"; . lib/common.sh; REALITY_ENABLE=1; reality_keygen; HOP_RANGE=25000-29999; HY2_PASSWORD=TESTPASSWORD123
  mkdir -p "$T/k"; save_state ) 2>"$T/kg" || { bad "reality_keygen"; cat "$T/kg"; }
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl2" >"$T/gc2" 2>&1 && ok "gen-clients(HOP+REALITY) 运行" || { bad "gen-clients(HOP+REALITY)"; cat "$T/gc2"; }
grep -q 'sing-box check 校验通过' "$T/gc2" && ok "sing-box check 校验通过(含 hop+reality 节点)" || skip "sing-box 未安装/未校验"
jq -e '[.outbounds[].tag]|length==3' "$T/cl2/singbox.json" >/dev/null && jq -e '.outbounds[1].server_ports==["25000:29999"] and .outbounds[2].tls.reality.enabled==true' "$T/cl2/singbox.json" >/dev/null && ok "singbox.json: 主节点 + HOP + REALITY" || bad "singbox.json 附加节点"
grep -q 'ports: 25000-29999' "$T/cl2/openclash.yaml" && grep -q 'reality-opts' "$T/cl2/openclash.yaml" && ok "openclash.yaml: HOP + REALITY 节点" || bad "openclash.yaml 附加节点"
[ "$(grep -c '^hysteria2://' "$T/cl2/hy2.txt")" = 2 ] && grep -q 'mport=25000-29999' "$T/cl2/hy2.txt" && grep -q '^vless://.*security=reality' "$T/cl2/hy2.txt" && ok "分享链接: HY2 + HOP(mport) + vless-reality" || bad "分享链接附加节点"
# 原节点在附加后仍然保持不变（与无附加时逐字节一致的那一行）
head -1 "$T/cl2/hy2.txt" | cmp -s - <(head -1 "$T/cl/hy2.txt" | sed 's/TESTPASSWORD123/TESTPASSWORD123/') && ok "原 HY2 链接第一行不变" || bad "原 HY2 链接被改动"
REALITY_PORT=8443 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl5" >"$T/gc5" 2>&1 && ok "gen-clients(REALITY_PORT=8443) 运行" || { bad "gen-clients(REALITY_PORT=8443)"; cat "$T/gc5"; }
jq -e '[.outbounds[]|select(.type=="vless")|.server_port]==[8443]' "$T/cl5/singbox.json" >/dev/null && grep -A3 'type: vless' "$T/cl5/openclash.yaml" | grep -q 'port: 8443' && grep -q '^vless://[^@]*@203.0.113.10:8443?' "$T/cl5/hy2.txt" && ok "客户端: REALITY 节点端口 8443（json/yaml/链接）" || bad "客户端 REALITY 端口"
echo "== gen-clients: 带宽 / --provider"
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --up-mbps 300 --down-mbps 300 --out "$T/cl3" >"$T/gc3" 2>&1 && ok "gen-clients(--provider, 300/300) 运行" || { bad "gen-clients(--provider)"; cat "$T/gc3"; }
[ "$(grep -c '^    up: "300 Mbps"' "$T/cl3/openclash.yaml")" = 2 ] && jq -e '[.outbounds[]|select(.type=="hysteria2")|.up_mbps==300 and .down_mbps==300]|all' "$T/cl3/singbox.json" >/dev/null && ok "带宽 300/300 写入 yaml 与 json（含 HOP 节点）" || bad "带宽未写入"
[ -f "$T/cl3/TestProv.yaml" ] && [ -f "$T/cl3/TestProv.json" ] && [ -f "$T/cl3/TestProv-hy2.txt" ] && cmp -s "$T/cl3/TestProv.yaml" "$T/cl3/openclash.yaml" && [ "$(stat -c %a "$T/cl3/TestProv.yaml")" = 600 ] && ok "交付副本 <Provider>.yaml/.json/-hy2.txt（600）" || bad "交付副本缺失/权限"
jq -e 'all(.outbounds[]; .tag|startswith("TestProv-")) and ([.outbounds[]|select(.type=="vless")|.tag]==["TestProv-VLESS-REALITY"])' "$T/cl3/singbox.json" >/dev/null && grep -qE '#TestProv-VLESS-REALITY$' "$T/cl3/hy2.txt" && ! grep -qE '#TestProv-VLESS-REALITY-SKYLINE' "$T/cl3/hy2.txt" && ok "节点名带 Provider 前缀（默认 REALITY=VLESS-REALITY，无 SKYLINE）" || bad "节点名前缀"
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --up-mbps 0 --down-mbps 0 --out "$T/cl4" >"$T/gc4" 2>&1 && ok "gen-clients(带宽 0 = BBR) 运行" || { bad "gen-clients(带宽0)"; cat "$T/gc4"; }
! grep -qE '^\s+(up|down):' "$T/cl4/openclash.yaml" && jq -e 'all(.outbounds[]; has("up_mbps")|not)' "$T/cl4/singbox.json" >/dev/null && [ ! -e "$T/cl4/TestProv.yaml" ] && ok "带宽 0：yaml/json 不写 up/down（客户端 BBR），无 provider 时不产副本" || bad "带宽 0 处理"
echo "== gen-clients: RITHMIC_PIN=1 → 另出电脑行情优化版 openclash-rithmic.yaml（独立 Rithmic select 组）；普通版/手机 json 不含 Rithmic"
RITHMIC_PIN=1 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl6" >"$T/gc6" 2>&1 && ok "gen-clients(RITHMIC_PIN=1) 运行（mihomo -t / sing-box check 同步校验）" || { bad "gen-clients(RITHMIC_PIN=1)"; cat "$T/gc6"; }
nd=$(grep -cvE '^\s*(#|$)' config/direct-pin-domains.txt); nc=$(grep -cvE '^\s*(#|$)' config/direct-pin-cidrs.txt)
Y6="$T/cl6/openclash-rithmic.yaml"
[ -f "$Y6" ] && [ "$(stat -c %a "$Y6")" = 600 ] && [ -f "$T/cl6/TestProv-Rithmic.yaml" ] && cmp -s "$Y6" "$T/cl6/TestProv-Rithmic.yaml" && [ "$(stat -c %a "$T/cl6/TestProv-Rithmic.yaml")" = 600 ] && ok "优化版 openclash-rithmic.yaml + 交付副本 <Provider>-Rithmic.yaml（600）" || bad "优化版文件缺失/权限"
if command -v mihomo >/dev/null || [ -x /home/box/bin/mihomo ]; then grep -q 'mihomo -t 校验通过: openclash-rithmic.yaml' "$T/gc6" && ok "mihomo -t 校验通过（优化版）" || bad "优化版未经 mihomo -t 校验"; else skip "mihomo 未安装"; fi
grep -q '^  - name: Rithmic$' "$Y6" && grep -A2 '^  - name: Rithmic$' "$Y6" | grep -q '^    type: select$' && ! grep -A20 '^  - name: Rithmic$' "$Y6" | grep -qE 'type: (url-test|load-balance)' && ok "优化版: 独立 Rithmic 组为 select（非 url-test/load-balance）" || bad "优化版 Rithmic 组类型"
diff <(clash_group_proxies "$Y6" Rithmic) <(printf '      - %s\n' TestProv-HY2-WARP DIRECT TestProv-HY2-WARP-HOP) >/dev/null && ok "优化版: Rithmic 组成员 = 主 HY2, DIRECT, HOP" || bad "优化版 Rithmic 组成员"
[ "$(grep -c '^  - DOMAIN-SUFFIX,.*,Rithmic,no-resolve$' "$Y6")" = "$nd" ] && [ "$(grep -c '^  - IP-CIDR,.*,Rithmic,no-resolve$' "$Y6")" = "$nc" ] && ok "优化版: Rithmic/ATAS 规则数 = 清单且指向 Rithmic 组（域名 $nd / 网段 $nc，均 no-resolve）" || bad "优化版规则数/目标"
quic=$(grep -n '^  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT$' "$Y6" | cut -d: -f1)
fr=$(grep -nE '^  - (DOMAIN-SUFFIX|IP-CIDR),.*,Rithmic,no-resolve$' "$Y6" | head -1 | cut -d: -f1)
lr=$(grep -nE '^  - (DOMAIN-SUFFIX|IP-CIDR),.*,Rithmic,no-resolve$' "$Y6" | tail -1 | cut -d: -f1)
gg=$(grep -n '^  - GEOSITE,google,PROXY$' "$Y6" | cut -d: -f1)
[ -n "$quic" ] && [ -n "$fr" ] && [ -n "$lr" ] && [ -n "$gg" ] && [ "$quic" -lt "$fr" ] && [ "$lr" -lt "$gg" ] && ok "优化版: Rithmic 规则在禁 QUIC 之后、GEOSITE,google 之前" || bad "优化版规则顺序"
! sed -n '/fake-ip-filter:/,/^hosts:/p' "$Y6" | grep -qE 'rithmic|theomne|atas|orderflow' && ok "优化版: Rithmic/ATAS 不在 fake-ip-filter" || bad "优化版 fake-ip-filter 含 Rithmic"
diff <(awk '
  $0=="  - name: Rithmic" {skip=1; next}
  skip && ($0=="" || $0=="rules:" || $0 ~ /^  - name: /) {skip=0}
  skip {next}
  $0 ~ /^  - (DOMAIN-SUFFIX|IP-CIDR),.*,Rithmic,no-resolve$/ {next}
  $0 ~ /^  # 3\. 专有业务/ {next}
  {print}
' "$Y6") "$T/cl6/openclash.yaml" >/dev/null && ok "优化版 = 普通版 + Rithmic 组与规则（其余逐行一致）" || bad "优化版与普通版有其它差异"
assert_mihomo_redlines "$Y6" "优化版 yaml"
! grep -qiE 'rithmic|theomne|atas\.net|orderflow' "$T/cl6/openclash.yaml" && ! grep -qiE 'rithmic|theomne|atas\.net|orderflow' "$T/cl6/singbox.json" && jq -e 'has("route")|not' "$T/cl6/singbox.json" >/dev/null && ok "RITHMIC_PIN=1: 普通版 yaml 与手机 singbox.json 不含 Rithmic/ATAS" || bad "普通版/手机 json 含 Rithmic"
STREAM_TUNE=1 RITHMIC_PIN=0 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl6" >"$T/gc7" 2>&1 && [ ! -e "$T/cl6/openclash-rithmic.yaml" ] && [ ! -e "$T/cl6/TestProv-Rithmic.yaml" ] && ok "RITHMIC_PIN=0 重跑（即使 STREAM_TUNE=1）：不出/清掉优化版文件" || bad "RITHMIC_PIN=0 残留优化版"
! grep -qi 'RITHMIC' "$T/cl2/openclash.yaml" && [ ! -e "$T/cl2/openclash-rithmic.yaml" ] && jq -e 'has("route")|not' "$T/cl2/singbox.json" >/dev/null && ok "默认(RITHMIC_PIN=0)：无优化版、客户端无 Rithmic 规则（与原来一致）" || bad "默认出现 Rithmic"
echo "== gen-clients: 跳跃间隔（纯整数） / Salamander 冷备节点"
grep -q '^    hop-interval: 30$' "$T/cl2/openclash.yaml" && ! grep -qE 'hop-interval: "' "$T/cl2/openclash.yaml" && jq -e '.outbounds[1].hop_interval=="30s" and (.outbounds[1]|has("hop_interval_max")|not)' "$T/cl2/singbox.json" >/dev/null && ok "默认跳跃间隔 30（纯整数，无字符串区间）" || bad "默认跳跃间隔"
( export SKYLINE_DIR="$T/k" HOP_INTERVAL=20-60; . lib/common.sh; SERVER_IP=203.0.113.10; SSH_PORT=40022; resolve_params; [ "$HOP_INTERVAL" = 30 ] ) && ok "旧 HOP_INTERVAL=20-60 在 resolve_params 回落到 30" || bad "20-60 未回落"
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --hop-interval 20-60 --out "$T/cl8" >"$T/gc8" 2>&1 && ok "gen-clients(--hop-interval 20-60) 仍可运行（回落到 30）" || { bad "gen-clients(--hop-interval 20-60)"; cat "$T/gc8"; }
grep -q '^    hop-interval: 30$' "$T/cl8/openclash.yaml" && ! grep -qE 'hop-interval: "' "$T/cl8/openclash.yaml" && jq -e '.outbounds[1].hop_interval=="30s" and (.outbounds[1]|has("hop_interval_max")|not)' "$T/cl8/singbox.json" >/dev/null && ok "旧区间 20-60：yaml/json 均写出纯整数 30，无 hop_interval_max" || bad "20-60 仍写出了字符串区间"
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --hop-interval 2 --out "$T/cl9" >/dev/null 2>&1 && bad "应拒绝 --hop-interval 2" || ok "拒绝 --hop-interval 2"
SALAMANDER_PORT=20443 SALAMANDER_PASSWORD=TESTSALAMANDERPW SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl10" >"$T/gc10" 2>&1 && ok "gen-clients(SALAMANDER_PORT) 运行" || { bad "gen-clients(SALAMANDER_PORT)"; cat "$T/gc10"; }
for f in openclash-salamander.yaml singbox-salamander.json hy2-salamander.txt TestProv-hy2-salamander.yaml TestProv-hy2-salamander.json TestProv-hy2-salamander.txt; do [ -f "$T/cl10/$f" ] && [ "$(stat -c %a "$T/cl10/$f")" = 600 ] && ok "冷备文件 $f（600）" || bad "冷备文件 $f 缺失/权限"; done
Y10="$T/cl10/openclash-salamander.yaml"
grep -q '^    obfs: salamander$' "$Y10" && grep -q '^    obfs-password: "TESTSALAMANDERPW"$' "$Y10" && grep -q '^    port: 20443$' "$Y10" && grep -q 'name: TestProv-HY2-LA-WARP-SALAMANDER-STANDBY\|SALAMANDER-STANDBY' "$Y10" && grep -q 'STANDBY' <(head -3 "$Y10") && ok "冷备 yaml: obfs salamander + 端口 20443 + 标 STANDBY" || bad "冷备 yaml 内容"
[ "$(grep -c 'type: hysteria2' "$Y10")" = 1 ] && ! grep -q 'reality-opts' "$Y10" && ok "冷备 yaml: 只含冷备单节点" || bad "冷备 yaml 混入其它节点"
grep -q 'mihomo -t 校验通过: openclash-salamander.yaml' "$T/gc10" && ok "mihomo -t 校验通过（冷备 yaml）" || skip "mihomo 未安装"
grep -q 'sing-box check 校验通过: singbox-salamander.json' "$T/gc10" && ok "sing-box check 校验通过（冷备 json）" || skip "sing-box 未安装"
jq -e '(.outbounds|length==1) and .outbounds[0].server_port==20443 and .outbounds[0].obfs.type=="salamander" and (.outbounds[0].tag|endswith("SALAMANDER-STANDBY"))' "$T/cl10/singbox-salamander.json" >/dev/null && ok "冷备 json: obfs salamander @20443" || bad "冷备 json"
grep -q '^hysteria2://TESTPASSWORD123@203.0.113.10:20443/?.*obfs=salamander&obfs-password=' "$T/cl10/hy2-salamander.txt" && ok "冷备分享链接 obfs=salamander" || bad "冷备分享链接"
! grep -q 'salamander' "$T/cl10/openclash.yaml" "$T/cl10/singbox.json" "$T/cl10/hy2.txt" && ok "主客户端文件不含冷备节点（不影响主配置）" || bad "主客户端文件混入冷备"
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl10" >/dev/null 2>&1 && [ ! -e "$T/cl10/openclash-salamander.yaml" ] && [ ! -e "$T/cl10/TestProv-hy2-salamander.yaml" ] && ok "无 SALAMANDER_PORT 重跑：清掉冷备文件" || bad "冷备文件残留"
SALAMANDER_PORT=20443 SALAMANDER_PASSWORD=TESTSALAMANDERPW SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --publish "$T/pub" --quiet >/dev/null 2>&1 && [ ! -e "$T/pub/openclash-salamander.yaml" ] && ok "--publish 订阅端点不发布冷备节点" || bad "--publish 发布了冷备"
echo "== gen-clients: 自动切换组 AUTO（url-test，仅 HY2）/ REALITY 后量子测试节点"
Y2="$T/cl2/openclash.yaml"
sed -n '/^proxy-groups:/,/^rules:/p' "$Y2" > "$T/pg2"
grep -A3 '^  - name: PROXY$' "$T/pg2" | grep -q '^      - AUTO$' && ok "AUTO 组在 PROXY 首位（默认选中）" || bad "AUTO 未在 PROXY 首位"
grep -A20 '^  - name: AUTO$' "$T/pg2" > "$T/ag"
grep -q '^    type: url-test$' "$T/ag" && ! grep -qE 'type: (fallback|load-balance)' "$T/ag" && diff <(clash_group_proxies "$Y2" AUTO) <(printf '      - HY2-WARP\n      - HY2-WARP-HOP\n') >/dev/null && ok "AUTO=url-test，仅含 HY2（主节点 → HOP），不含 REALITY" || bad "AUTO 组成员/类型"
grep -q '^    url: http://www.gstatic.com/generate_204$' "$T/ag" && grep -q '^    interval: 300$' "$T/ag" && grep -q '^    tolerance: 50$' "$T/ag" && ! grep -q '^    lazy:' "$T/ag" && ! grep -q '^    timeout:' "$T/ag" && ok "AUTO 健康检查: gstatic generate_204, interval 300, tolerance 50" || bad "AUTO 健康检查参数"
grep -A8 '^  - name: PROXY$' "$T/pg2" | grep -q '^      - HY2-WARP$' && grep -A8 '^  - name: PROXY$' "$T/pg2" | grep -q '^      - VLESS-REALITY$' && grep -A8 '^  - name: PROXY$' "$T/pg2" | grep -q '^      - DIRECT$' && ok "PROXY 手选组保留原节点 + DIRECT" || bad "PROXY 手选组缺原节点"
jq -e '[.outbounds[].type]|all(.=="hysteria2" or .=="vless")' "$T/cl2/singbox.json" >/dev/null && ok "singbox.json 只含节点（NetProxy 订阅不接受 urltest/selector）" || bad "singbox.json 混入分组"
CLIENT_AUTO_GROUP=0 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl11" --quiet >/dev/null 2>&1
! grep -q 'AUTO' "$T/cl11/openclash.yaml" && diff <(clash_strip_auto "$Y2") "$T/cl11/openclash.yaml" >/dev/null && ok "CLIENT_AUTO_GROUP=0: 无 AUTO，其余与默认逐行一致" || bad "CLIENT_AUTO_GROUP=0 输出"
SALAMANDER_PORT=20443 SALAMANDER_PASSWORD=TESTSALAMANDERPW SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl15" --quiet >/dev/null 2>&1
[ -s "$T/cl15/openclash-salamander.yaml" ] && ! grep -q 'AUTO' "$T/cl15/openclash-salamander.yaml" && grep -q '^      - AUTO$' "$T/cl15/openclash.yaml" && ok "冷备单节点 yaml 不生成 AUTO 组（主 yaml 照常有）" || bad "冷备 yaml 的 AUTO 组"
SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl12" --quiet >/dev/null 2>&1 && grep -q '^  - name: TestProv-AUTO$' "$T/cl12/openclash.yaml" && grep -q '^      - TestProv-AUTO$' "$T/cl12/openclash.yaml" && ok "--provider: 组名 <Provider>-AUTO" || bad "--provider AUTO 组名"
CLIENT_HEALTH_URL='http://x" ;rm' SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl13" --quiet >/dev/null 2>&1 && bad "应拒绝非法 CLIENT_HEALTH_URL" || ok "拒绝非法 CLIENT_HEALTH_URL"
REALITY_PQ_TEST=1 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl14" >"$T/gc14" 2>&1 && ok "gen-clients(REALITY_PQ_TEST=1) 运行" || { bad "gen-clients(REALITY_PQ_TEST=1)"; cat "$T/gc14"; }
Y14="$T/cl14/openclash.yaml"
grep -q 'mihomo -t 校验通过: openclash.yaml' "$T/gc14" && ok "mihomo -t 校验通过（含 PQ 测试节点）" || skip "mihomo 未安装"
[ "$(grep -c 'support-x25519mlkem768: true' "$Y14")" = 1 ] && grep -B16 'support-x25519mlkem768: true' "$Y14" | grep -q 'name: TestProv-VLESS-REALITY-PQ-TEST' && ok "PQ 测试节点: 独立节点 + support-x25519mlkem768" || bad "PQ 测试节点内容"
diff <(sed '/^  - name: TestProv-VLESS-REALITY-PQ-TEST$/,/support-x25519mlkem768: true$/d; /^      - TestProv-VLESS-REALITY-PQ-TEST$/d' "$Y14") "$T/cl12/openclash.yaml" >/dev/null && ok "PQ 测试节点不改原节点（去掉后与默认逐行一致）" || bad "PQ 测试节点影响了其它内容"
! clash_group_proxies "$Y14" TestProv-AUTO | grep -q 'PQ-TEST' && ! clash_group_proxies "$Y14" TestProv-AUTO | grep -q 'VLESS-REALITY' && ok "PQ / REALITY 测试节点不进 AUTO（仅 HY2）" || bad "PQ 测试节点进了 AUTO"
cmp -s "$T/cl14/singbox.json" "$T/cl12/singbox.json" && cmp -s "$T/cl14/hy2.txt" "$T/cl12/hy2.txt" && ok "PQ 测试节点不进 json / 分享链接" || bad "PQ 测试节点影响 json/链接"
echo "== gen-clients: CLASH_LAYOUT=plain（yaml 无前缀命名；AUTO 仅含 HY2）"
CLASH_LAYOUT=plain CLASH_REALITY_NAME=VLESS-REALITY-LA REALITY_PQ_TEST=1 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl16" >"$T/gc16" 2>&1 && ok "gen-clients(CLASH_LAYOUT=plain) 运行" || { bad "gen-clients(CLASH_LAYOUT=plain)"; cat "$T/gc16"; }
Y16="$T/cl16/TestProv.yaml"
grep -q 'mihomo -t 校验通过: openclash.yaml' "$T/gc16" && ok "mihomo -t 校验通过（plain）" || skip "mihomo 未安装"
diff <(grep -E '^  - name: ' <(sed -n '/^proxies:/,/^proxy-groups:/p' "$Y16")) <(printf '  - name: %s\n' HY2-WARP HY2-WARP-HOP VLESS-REALITY-LA VLESS-REALITY-LA-PQ) >/dev/null && ok "plain: 节点名无前缀，REALITY 用 CLASH_REALITY_NAME，PQ 名 -PQ" || bad "plain 节点名"
diff <(sed -n '/^  - name: PROXY$/,/^  - name: AUTO$/p' "$Y16" | grep -E '^      - ') <(printf '      - %s\n' AUTO HY2-WARP HY2-WARP-HOP VLESS-REALITY-LA VLESS-REALITY-LA-PQ DIRECT) >/dev/null && ok "plain: PROXY = AUTO, HY2, HOP, REALITY, PQ, DIRECT" || bad "plain PROXY 顺序"
diff <(clash_group_proxies "$Y16" AUTO) <(printf '      - %s\n' HY2-WARP HY2-WARP-HOP) >/dev/null && grep -q '^    type: url-test$' <(sed -n '/^  - name: AUTO$/,/^rules:/p' "$Y16") && grep -q '^    tolerance: 50$' <(sed -n '/^  - name: AUTO$/,/^rules:/p' "$Y16") && ok "plain: AUTO(url-test) 仅含 HY2（主节点 → HOP），tolerance 50" || bad "plain AUTO 顺序"
! grep -q 'TestProv-' "$Y16" && jq -e '[.outbounds[]|select(.type=="vless")|.tag]==["TestProv-VLESS-REALITY-LA"]' "$T/cl16/TestProv.json" >/dev/null && grep -qE '#TestProv-VLESS-REALITY-LA$' "$T/cl16/TestProv-hy2.txt" && ! grep -qiE 'REALITY.*SKYLINE|SKYLINE.*REALITY' <(jq -r '.outbounds[].tag' "$T/cl16/TestProv.json"; grep -oE '#[^[:space:]]+$' "$T/cl16/TestProv-hy2.txt") && ok "plain: yaml 无前缀；json/链接 REALITY 也用 CLASH_REALITY_NAME（带 Provider 前缀，无 SKYLINE）" || bad "plain json/链接命名"
diff <(sed -E 's/TestProv-//; s/VLESS-REALITY-PQ-TEST/__PQ__/g; s/VLESS-REALITY/VLESS-REALITY-LA/g; s/__PQ__/VLESS-REALITY-LA-PQ/g' "$Y14" | grep -vE '^      - (HY2-WARP(-HOP)?|VLESS-REALITY-LA(-PQ)?)$') <(grep -vE '^      - (HY2-WARP(-HOP)?|VLESS-REALITY-LA(-PQ)?)$' "$Y16") >/dev/null && ok "plain: 除改名与组成员顺序外与 classic 逐行一致（凭据/端口/规则不变）" || bad "plain 改动超出命名/分组"
CLASH_LAYOUT=bogus SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl17" --quiet >/dev/null 2>&1 && bad "应拒绝非法 CLASH_LAYOUT" || ok "拒绝非法 CLASH_LAYOUT"
CLASH_LAYOUT=plain CLASH_REALITY_NAME='a b' SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl17" --quiet >/dev/null 2>&1 && bad "应拒绝非法 CLASH_REALITY_NAME" || ok "拒绝非法 CLASH_REALITY_NAME"
echo "== 测速端口（SPEEDTEST_PORT / tools/speedtest-port.sh）"
( export SKYLINE_DIR="$T/stk"; mkdir -p "$T/stk"; . lib/common.sh; SERVER_IP=203.0.113.10; SSH_PORT=40022; EXTRA_TCP_PORTS=8080; EXTRA_UDP_PORTS=""; SPEEDTEST_PORT=9527; resolve_params; render_nftables ) > "$T/st.nft" 2>"$T/st.err"
! grep -q 'dport 9527' "$T/st.nft" && grep -q 'tcp dport 8080 ct state new accept' "$T/st.nft" && ok "SPEEDTEST_PORT 不进 nftables.conf（默认关闭），EXTRA 端口照旧" || { bad "SPEEDTEST_PORT 渲染"; cat "$T/st.err"; }
( export SKYLINE_DIR="$T/stk"; . lib/common.sh; SERVER_IP=203.0.113.10; SSH_PORT=40022; EXTRA_TCP_PORTS=9527; SPEEDTEST_PORT=9527; resolve_params ) >/dev/null 2>&1 && bad "应拒绝 SPEEDTEST_PORT 与 EXTRA_TCP_PORTS 重复" || ok "拒绝 SPEEDTEST_PORT 与 EXTRA_*_PORTS 重复"
( export SKYLINE_DIR="$T/stk"; . lib/common.sh; SERVER_IP=203.0.113.10; SSH_PORT=40022; SPEEDTEST_PORT=40022; resolve_params ) >/dev/null 2>&1 && bad "应拒绝 SPEEDTEST_PORT=SSH 端口" || ok "拒绝 SPEEDTEST_PORT=SSH 端口"
grep -qE '^STATE_VARS=.* SPEEDTEST_PORT SPEEDTEST_SERVICE CLIENT_AUTO_GROUP CLIENT_HEALTH_URL REALITY_PQ_TEST CLASH_LAYOUT CLASH_REALITY_NAME ' lib/common.sh && ok "SPEEDTEST_* / CLIENT_AUTO_GROUP / CLIENT_HEALTH_URL / REALITY_PQ_TEST 在 STATE_VARS" || bad "新变量未持久化"
bash -n tools/speedtest-port.sh && grep -q 'runtime only' tools/speedtest-port.sh && grep -q 'systemd-run' tools/speedtest-port.sh && ok "speedtest-port.sh: 窗口=运行时规则 + 定时自动关" || bad "speedtest-port.sh 结构"
echo "== 回程监测: warp-svc 内存快照"
( export SKYLINE_DIR="$T/k"; . lib/common.sh; MONITOR_TARGETS_SP="192.0.2.1" MONITOR_KEEP_DAYS=30 MONITOR_NT_GEO="-g en" render_tpl templates/skyline-route-monitor.sh.tpl ) > "$T/rm.sh" 2>/dev/null
bash -n "$T/rm.sh" && grep -q 'smaps_rollup' "$T/rm.sh" && grep -q 'warp-mem.tsv' "$T/rm.sh" && ! grep -qE 'systemctl (restart|stop|kill).*warp' "$T/rm.sh" && ok "监测脚本记录 warp-svc RSS/PSS/Swap（只记录不重启）" || bad "warp-svc 内存快照"
echo "== reality 密钥与参考工具推导一致"
if command -v xray >/dev/null || [ -x /workspace/tools/xray ]; then
  XB=$(command -v xray || echo /workspace/tools/xray)
  ( . lib/common.sh; REALITY_ENABLE=1; reality_keygen; got=$("$XB" x25519 -i "$REALITY_PRIVATE_KEY" | awk -F': *' 'tolower($1) ~ /(public|password)/ {print $2}' | tr -d '[:space:]'); [ "$got" = "$REALITY_PUBLIC_KEY" ] ) && ok "openssl 生成的 x25519 公私钥与 xray 推导一致" || bad "x25519 公私钥不一致"
else skip "xray 未安装"; fi

echo "== 订阅端点冒烟 (本机高位端口 + 自签证书)"
if command -v python3 >/dev/null; then
  mkdir -p "$T/sub"; cp "$T/cl/"* "$T/sub/"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=localhost" -keyout "$T/k.pem" -out "$T/c.pem" 2>/dev/null
  TOK=$(openssl rand -base64 24 | tr '+/' '-_' | tr -d '=\n'); PORT=$(shuf -i 40000-49999 -n1)
  SKYLINE_SUB_TOKEN="$TOK" python3 templates/skyline-sub-server.py --root "$T/sub" --cert "$T/c.pem" --key "$T/k.pem" --port "$PORT" --bind 127.0.0.1 >"$T/sub.log" 2>&1 & SPID=$!
  sleep 1.5
  U="https://127.0.0.1:$PORT"
  c() { curl -ks -o "$T/body" -w '%{http_code}' --max-time 5 "$@"; }
  [ "$(c "$U/$TOK/openclash.yaml")" = 200 ] && cmp -s "$T/body" "$T/sub/openclash.yaml" && ok "token 正确: openclash.yaml 200 且内容一致" || bad "openclash.yaml 获取"
  [ "$(c "$U/$TOK/singbox.json")" = 200 ] && jq -e .outbounds "$T/body" >/dev/null && ok "singbox.json 200" || bad "singbox.json 获取"
  [ "$(c "$U/${TOK}x/openclash.yaml")" = 404 ] && ok "错误 token → 404" || bad "错误 token 应 404"
  [ "$(c "$U/")" = 404 ] && ok "根路径 → 404" || bad "根路径应 404"
  [ "$(c "$U/$TOK/../../etc/passwd")" = 404 ] && ok "路径穿越 → 404" || bad "路径穿越应 404"
  [ "$(c "$U/$TOK/secrets")" = 404 ] && ok "非白名单文件 → 404" || bad "非白名单文件应 404"
  [ "$(c -X POST "$U/$TOK/openclash.yaml")" = 404 ] && ok "POST → 404" || bad "POST 应 404"
  python3 -c 'import socket,sys,time; s=socket.create_connection(("127.0.0.1", int(sys.argv[1]))); time.sleep(30)' "$PORT" >/dev/null 2>&1 &
  HPID=$!
  sleep 0.3
  python3 -c 'import socket,sys; s=socket.create_connection(("127.0.0.1", int(sys.argv[1]))); s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n"); s.close()' "$PORT" >/dev/null 2>&1 || true
  t0=$(date +%s)
  code=$(c "$U/$TOK/openclash.yaml")
  t1=$(date +%s)
  [ "$code" = 200 ] && cmp -s "$T/body" "$T/sub/openclash.yaml" && [ $((t1 - t0)) -le 5 ] && ok "G1: 挂起连接与畸形 TLS 后 5 秒内 200 且内容一致" || bad "G1: 订阅端被阻塞或内容不一致"
  kill "$HPID" 2>/dev/null || true
  wait "$HPID" 2>/dev/null || true
  [ -s "$T/sub.log" ] && { bad "服务端日志不应有内容(避免 token 落盘)"; head -3 "$T/sub.log"; } || ok "服务端不写访问日志"
  kill "$SPID" 2>/dev/null; SPID=""
else skip "python3 缺失"; fi

echo "== 审计修复项（REALITY_CLIENT_PQ / 健康检查参数 / 续期时刻 / 回程监测隐私 / 主机精简）"
REALITY_CLIENT_PQ=1 CLASH_LAYOUT=plain CLASH_REALITY_NAME=VLESS-REALITY-LA REALITY_PQ_TEST=1 CLIENT_HEALTH_INTERVAL=120 CLIENT_HEALTH_TIMEOUT=1500 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl20" >"$T/gc20" 2>&1 && ok "gen-clients(REALITY_CLIENT_PQ=1 + 健康参数) 运行" || { bad "gen-clients(REALITY_CLIENT_PQ=1)"; cat "$T/gc20"; }
Y20="$T/cl20/TestProv.yaml"; [ -s "$Y20" ] || Y20="$T/cl20/openclash.yaml"
grep -q 'mihomo -t 校验通过' "$T/gc20" && ok "mihomo -t 通过（REALITY_CLIENT_PQ=1）" || skip "mihomo 未安装"
[ "$(grep -c 'support-x25519mlkem768: true' "$Y20")" = 2 ] && sed -n '/^  - name: VLESS-REALITY-LA$/,/^  - name: /p' "$Y20" | grep -q 'support-x25519mlkem768: true' && ok "REALITY_CLIENT_PQ=1: 主 REALITY 节点也带 support-x25519mlkem768（节点名不变）" || bad "REALITY_CLIENT_PQ=1 主节点"
diff <(grep -v 'support-x25519mlkem768' "$Y20" | sed -E 's/^    interval: 120$/    interval: 300/') <(grep -v 'support-x25519mlkem768' "$Y16") >/dev/null && ok "REALITY_CLIENT_PQ / 健康参数只改这几行（凭据/端口/规则不变）" || bad "REALITY_CLIENT_PQ / 健康参数改动超出预期"
sed -n '/^  - name: AUTO$/,/^rules:/p' "$Y20" | grep -q '^    interval: 120$' && sed -n '/^  - name: AUTO$/,/^rules:/p' "$Y20" | grep -q '^    tolerance: 50$' && ok "AUTO 健康检查 interval 120s + tolerance 50（CLIENT_HEALTH_INTERVAL）" || bad "CLIENT_HEALTH_* 未生效"
cmp -s "$T/cl20/TestProv.json" "$T/cl16/TestProv.json" && cmp -s "$T/cl20/TestProv-hy2.txt" "$T/cl16/TestProv-hy2.txt" && ok "REALITY_CLIENT_PQ / 健康参数不影响 json / 分享链接（手机无需重导）" || bad "REALITY_CLIENT_PQ 影响了 json/链接"
REALITY_PQ_TEST=1 SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl21" --quiet >/dev/null 2>&1; cmp -s "$T/cl21/openclash.yaml" "$T/cl14/openclash.yaml" && ok "默认（REALITY_CLIENT_PQ=0、健康 300/3000）yaml 与之前逐字节一致" || bad "默认 yaml 变了"
CLASH_LAYOUT=plain SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --out "$T/cl22" --quiet >/dev/null 2>&1
diff <(clash_group_proxies "$T/cl22/openclash.yaml" AUTO) <(printf '      - %s\n' HY2-WARP HY2-WARP-HOP) >/dev/null && ok "plain 无 PQ: AUTO 仅含 HY2（主节点 → HOP，默认无 SKYLINE）" || bad "plain 无 PQ AUTO 顺序"
# 显式指定含 SKYLINE 的 REALITY 名时允许出现（用户主动写进 CLASH_REALITY_NAME）
CLASH_LAYOUT=plain CLASH_REALITY_NAME=VLESS-REALITY-SKYLINE SKYLINE_DIR="$T/k" ./gen-clients.sh --server-ip 203.0.113.10 --provider TestProv --out "$T/cl23" --quiet >/dev/null 2>&1
jq -e '[.outbounds[]|select(.type=="vless")|.tag]==["TestProv-VLESS-REALITY-SKYLINE"]' "$T/cl23/singbox.json" >/dev/null && grep -q '^  - name: VLESS-REALITY-SKYLINE$' "$T/cl23/openclash.yaml" && grep -q '#TestProv-VLESS-REALITY-SKYLINE$' "$T/cl23/hy2.txt" && ok "显式 CLASH_REALITY_NAME=...-SKYLINE 时三端一致带 SKYLINE" || bad "显式 SKYLINE 命名"
( export SKYLINE_DIR="$T/k" CLIENT_HEALTH_INTERVAL=120 CLIENT_HEALTH_TIMEOUT=1500 CERT_RENEW_AT=04:07 SWAP_MB=512 JOURNAL_MAX=50M LEAN_SERVICES=1 MONITOR_GEOIP=0 MONITOR_RANDOM_DELAY=1800 REALITY_CLIENT_PQ=1; . lib/common.sh; SERVER_IP=203.0.113.10; SSH_PORT=40022; resolve_params ) >/dev/null 2>&1 && ok "合法的审计修复参数通过校验（对照组）" || bad "合法审计参数被拒绝"
for bad_v in "CLIENT_HEALTH_INTERVAL=5" "CLIENT_HEALTH_TIMEOUT=99" "REALITY_CLIENT_PQ=2" "CERT_RENEW_AT=4:7" "SWAP_MB=abc" "JOURNAL_MAX=50" "LEAN_SERVICES=yes" "MONITOR_GEOIP=x" "MONITOR_RANDOM_DELAY=99999"; do
  ( export SKYLINE_DIR="$T/k"; export "${bad_v?}"; . lib/common.sh; SERVER_IP=203.0.113.10; SSH_PORT=40022; resolve_params ) >/dev/null 2>&1 && bad "应拒绝 $bad_v" || ok "拒绝非法 $bad_v"
done
( export SKYLINE_DIR="$T/k"; . lib/common.sh; CERT_RENEW_AT=04:07; cert_renew_cron_line /root/skyline ) > "$T/cron1" 2>/dev/null
exp=$(date -d "TZ=\"Asia/Shanghai\" $(TZ=Asia/Shanghai date +%F) 04:07" +'%-M %-H')
[ "$(cut -d' ' -f1,2 "$T/cron1")" = "$exp" ] && grep -q ' \* \* \* /root/skyline/renew-cert.sh >> /var/log/acme-renew.log 2>&1$' "$T/cron1" && ok "续期 cron: 北京时间 04:07 换算为本机时区、每天一次" || bad "续期 cron 换算: $(cat "$T/cron1")"
( export SKYLINE_DIR="$T/k"; . lib/common.sh; CERT_RENEW_AT=04:07; TZ=UTC cert_renew_cron_line /x ) | grep -q '^7 20 \* \* \* ' && ok "续期 cron: UTC 服务器 → 20:07 UTC（= 北京 04:07）" || bad "续期 cron UTC 换算"
! grep -q '2,8,14,20' deploy-skyline.sh && grep -q 'cert_renew_cron_line' deploy-skyline.sh && ok "deploy-skyline: 续期 cron 不再每天 4 次" || bad "deploy-skyline 续期 cron"
TB="$T/tun2"; DR --route-monitor --monitor-targets 198.51.100.1 --monitor-geoip 0 --monitor-random-delay 1800 --swap-mb 512 --journal-max 50M --lean-services --cert-renew-at 03:30 --reality-client-pq --client-health 120,1500 --render-dir "$TB" >"$T/tun2.o" 2>&1 && ok "dry-run: 审计修复新选项" || { bad "dry-run: 审计修复新选项"; tail -8 "$T/tun2.o"; }
grep -q -- '-d disable-geoip --table' "$TB/usr/local/sbin/skyline-route-monitor.sh" && ! grep -q -- '-g en' "$TB/usr/local/sbin/skyline-route-monitor.sh" && grep -q '^RandomizedDelaySec=1800$' "$TB/etc/systemd/system/skyline-route-monitor.timer" && ok "回程监测: --monitor-geoip 0 → disable-geoip；随机延迟 1800s" || bad "回程监测隐私选项"
grep -q -- '-g en --table' "$TA/usr/local/sbin/skyline-route-monitor.sh" && ! grep -q 'RandomizedDelaySec' "$TA/etc/systemd/system/skyline-route-monitor.timer" && ok "回程监测默认（GEOIP=1、无随机延迟）与旧版一致" || bad "回程监测默认变了"
grep -qx 'vm.swappiness=10' "$TB/etc/sysctl.d/99-skyline-swap.conf" && grep -qx 'SystemMaxUse=50M' "$TB/etc/systemd/journald.conf.d/50-skyline.conf" && ok "SWAP_MB / JOURNAL_MAX 渲染" || bad "SWAP_MB / JOURNAL_MAX 渲染"
[ ! -e "$T/r1/etc/sysctl.d/99-skyline-swap.conf" ] && [ ! -e "$T/r1/etc/systemd/journald.conf.d/50-skyline.conf" ] && ok "默认: 无 swap / journald 文件" || bad "默认渲染出现 swap/journald 文件"
grep -qx 'OOMScoreAdjust=-500' templates/skyline-box.service.tpl && ok "skyline-box.service: OOMScoreAdjust=-500" || bad "skyline-box.service 缺 OOMScoreAdjust"
for v in REALITY_CLIENT_PQ CLIENT_HEALTH_INTERVAL CLIENT_HEALTH_TIMEOUT CERT_RENEW_AT MONITOR_GEOIP MONITOR_RANDOM_DELAY SWAP_MB JOURNAL_MAX LEAN_SERVICES; do grep -qE "^STATE_VARS=.* $v( |\")" lib/common.sh || bad "$v 未持久化"; done; ok "审计修复新变量都在 STATE_VARS"
for t in apply-host-tune tidy-backups; do bash -n "tools/$t.sh" && "tools/$t.sh" --help >/dev/null 2>&1 && ok "tools/$t.sh 语法 + --help" || bad "tools/$t.sh"; done
D="$T/tidy"; mkdir -p "$D/skyline"; for h in 01 02 03 04; do mkdir "$D/skyline-backup-routemon-20261030-${h}0000"; touch -d "2026-10-30 $h:00" "$D/skyline-backup-routemon-20261030-${h}0000"; done
mkdir "$D/skyline-backup-audit-20261001-000000"; touch -d "2026-10-01" "$D/skyline-backup-audit-20261001-000000"; for i in 1 2 3 4 5; do echo x > "$D/skyline/kit-prev-$i.tgz"; chmod 644 "$D/skyline/kit-prev-$i.tgz"; touch -d "2026-10-2$i" "$D/skyline/kit-prev-$i.tgz"; done
mkdir -p "$T/tidy-managed"; printf 'SKYLINE_SCHEMA=2\n' > "$T/tidy-managed/state.env"
SKYLINE_DIR="$T/tidy-managed" TIDY_ROOT="$D" TIDY_SKYLINE_DIR="$D/skyline" tools/tidy-backups.sh --check >/dev/null 2>&1 && [ "$(ls -d "$D"/skyline-backup-* | wc -l)" = 5 ] && ok "tidy-backups --check 不删除" || bad "tidy-backups --check 改动了文件"
SKYLINE_DIR="$T/tidy-managed" TIDY_ROOT="$D" TIDY_SKYLINE_DIR="$D/skyline" tools/tidy-backups.sh --apply >/dev/null 2>&1
[ ! -e "$D/skyline-backup-routemon-20261030-010000" ] && [ -e "$D/skyline-backup-routemon-20261030-040000" ] && [ -e "$D/skyline-backup-audit-20261001-000000" ] && [ "$(ls "$D/skyline" | wc -l)" = 3 ] && [ ! -e "$D/skyline/kit-prev-1.tgz" ] && [ "$(stat -c %a "$D/skyline/kit-prev-5.tgz")" = 600 ] && ok "tidy-backups: 每类留最新 3 份、audit 永远保留、权限收紧 600" || bad "tidy-backups 行为"

echo "== v2.1.0 回归 (A1-A9)"
# A1: render_singbox_config 与 render_all 末尾换行一致、5 个工具无 printf %s 截断、无 /var/log/xray、diff 脱敏 outbounds
( export SKYLINE_DIR="$T/gw0d"; mkdir -p "$T/gw0d"; . ./lib/common.sh
  SERVER_IP=203.0.113.10; SSH_PORT=40022; HY2_PASSWORD=fixedfixedfixedfixed; REALITY_ENABLE=0; FALLBACK_PORT=""; HOP_RANGE=""; WS_BACKUP_MODE=off; SSH_TRANSITION=0
  resolve_params
  render_singbox_config > "$T/direct-sb.json"
  render_all "$T/direct-all" ) >/dev/null 2>&1
cmp -s "$T/direct-sb.json" "$T/direct-all/usr/local/etc/sing-box/config.json" && [ "$(tail -c1 "$T/direct-sb.json" | wc -l)" = 1 ] && ok "A1: render_singbox_config 保留尾换行且与 render_all 逐字节相等" || bad "A1: render_singbox_config 换行/字节不一致"
a1_tools=(tools/apply-stream-tune.sh tools/drop-fallback.sh tools/salamander.sh tools/set-static-socks.sh tools/switch-reality-dest.sh)
if ! grep -q 'printf %s "\$(render_singbox_config)"' "${a1_tools[@]}"; then
  ok "A1: 5 个维护工具不再用 printf %s 剥离换行符"
else
  bad "A1: 仍有维护工具使用 printf %s"
fi
if ! grep -q '/var/log/xray' tools/apply-stream-tune.sh tools/salamander.sh; then
  ok "A1: apply-stream-tune / salamander 不再引用 /var/log/xray"
else
  bad "A1: 仍引用 /var/log/xray"
fi
grep -q '\.outbounds\[\]\.password' tools/apply-stream-tune.sh && grep -q '\.outbounds\[\]\.username' tools/apply-stream-tune.sh && \
  grep -q '\.outbounds\[\]\.password' tools/switch-reality-dest.sh && grep -q '\.outbounds\[\]\.username' tools/switch-reality-dest.sh && \
  ok "A1: apply-stream-tune / switch-reality-dest diff 脱敏含 outbounds 凭据" || bad "A1: diff 脱敏缺少 outbounds 凭据"

# A3: rotate-secrets.sh 覆盖 Salamander + WS 凭据轮换与恢复
bash -n tools/rotate-secrets.sh && grep -q 'SALAMANDER_PASSWORD=' tools/rotate-secrets.sh && grep -q 'WS_UUID=' tools/rotate-secrets.sh && \
  grep -q 'WS_PATH=' tools/rotate-secrets.sh && grep -q 'ws-state\.json' tools/rotate-secrets.sh && \
  ok "A3: rotate-secrets.sh 覆盖 Salamander + WS 轮换与备份还原" || bad "A3: rotate-secrets.sh 结构缺失"

# A4: 备份收口至 /root/skyline-backup-* 且 cleanup-stale/verify 扫 *.bak.* + sing-box
if ! grep -q '\$CFG\.bak\.' tools/drop-fallback.sh tools/set-static-socks.sh && \
   grep -q '/root/skyline-backup-dropfallback-' tools/drop-fallback.sh && \
   grep -q '/root/skyline-backup-staticsocks-' tools/set-static-socks.sh && \
   grep -q '/usr/local/etc/sing-box' tools/cleanup-stale.sh && \
   grep -q '\*\.bak\.\*' tools/cleanup-stale.sh && grep -q '\*\.bak\.\*' verify-skyline.sh; then
  ok "A4: 备份目录收口且陈旧副本扫描含 sing-box 与 *.bak.*"
else
  bad "A4: 陈旧备份收口/扫描规则缺失"
fi

# A5: skyline-box.service 沙箱收紧
SB_SVC="$T/r9/etc/systemd/system/skyline-box.service"
if ! grep -qE 'CAP_NET_ADMIN|CAP_NET_RAW' "$SB_SVC" && \
   grep -qx 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE' "$SB_SVC" && \
   grep -qx 'AmbientCapabilities=CAP_NET_BIND_SERVICE' "$SB_SVC" && \
   grep -qx 'ProtectSystem=strict' "$SB_SVC" && \
   grep -qx 'ReadWritePaths=-/var/log/skyline' "$SB_SVC" && \
   grep -qx 'ProtectHome=true' "$SB_SVC" && \
   grep -qx 'PrivateTmp=true' "$SB_SVC" && \
   grep -qx 'PrivateDevices=true' "$SB_SVC" && \
   grep -qx 'ProtectKernelTunables=true' "$SB_SVC" && \
   grep -qx 'ProtectKernelModules=true' "$SB_SVC" && \
   grep -qx 'ProtectControlGroups=true' "$SB_SVC" && \
   grep -qx 'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK' "$SB_SVC"; then
  ok "A5: skyline-box.service 已收紧权限并补齐沙箱指令"
else
  bad "A5: skyline-box.service 沙箱断言失败"
fi

# A7: warp-watchdog 渲染与行为结构校验
WD_DEF="$T/r1/usr/local/sbin/warp-watchdog.sh"
WD_V6="$T/gw/usr/local/sbin/warp-watchdog.sh"
if bash -n "$WD_DEF" && bash -n "$WD_V6" && \
   grep -q 'PROXY_PORT="40000"' "$WD_DEF" && grep -q 'CHECK_V6="0"' "$WD_DEF" && \
   grep -q 'CHECK_V6="1"' "$WD_V6" && grep -q 'flock -n 9' "$WD_DEF" && \
   grep -q 'https://www.cloudflare.com/cdn-cgi/trace' "$WD_DEF" && \
   grep -q 'systemctl restart warp-svc' "$WD_DEF"; then
  ok "A7: warp-watchdog 模板渲染（端口/v6 标志/flock/trace/升级恢复）通过"
else
  bad "A7: warp-watchdog 渲染校验失败"
fi

# A8: 纯 openssl 公钥推导与 verify-skyline.sh WS 脱敏
( . ./lib/common.sh; unset REALITY_UUID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID
  reality_keygen; got=$(reality_pubkey_from_privkey "$REALITY_PRIVATE_KEY")
  [ -n "$got" ] && [ "$got" = "$REALITY_PUBLIC_KEY" ] ) && ok "A8: pure-openssl 公钥推导与 reality_keygen 一致" || bad "A8: 公钥推导失败"
if ! grep -q 'xray x25519' verify-skyline.sh && grep -q 'WS_UUID' verify-skyline.sh && grep -q 'WS_PATH' verify-skyline.sh; then
  ok "A8: verify-skyline.sh 已移除 xray 依赖并脱敏 WS 凭据"
else
  bad "A8: verify-skyline.sh 断言失败"
fi

# A9: 清理 AI_CLASH_RULE 死代码
if ! grep -q 'AI_CLASH_RULE' gen-clients.sh lib/common.sh; then
  ok "A9: gen-clients.sh / lib/common.sh 已移除 AI_CLASH_RULE"
else
  bad "A9: 仍残留 AI_CLASH_RULE"
fi

echo "== v2.1.1 回归 (C1-C4 / D1-D3)"
# C1: deploy-skyline.sh 检查 WS 状态文件 (不仅限 sidecar unit)
grep -q 'state\.json' deploy-skyline.sh && grep -q 'WS_STATE_PATH' deploy-skyline.sh && \
  ok "C1: deploy-skyline.sh 检查 WS state.json 避免 --backend main 重跑误判" || bad "C1: deploy-skyline.sh 未检查 state.json"

# C2: rotate-secrets.sh 刷新 /var/lib/skyline-sub 后恢复 root:xray 750/640 权限
grep -q 'chown -R root:xray /var/lib/skyline-sub' tools/rotate-secrets.sh && \
  grep -q 'chmod 750 /var/lib/skyline-sub' tools/rotate-secrets.sh && \
  grep -q 'chmod 640 /var/lib/skyline-sub/\*' tools/rotate-secrets.sh && \
  ok "C2: rotate-secrets.sh 刷新订阅目录后恢复 root:xray 750/640 权限" || bad "C2: rotate-secrets.sh 缺少订阅目录权限恢复"

# C3: warp-watchdog 与 verify-skyline 过滤 ::ffff: 映射地址
if grep -q '\^::ffff:' templates/warp-watchdog.sh.tpl && grep -q '\^::ffff:' verify-skyline.sh; then
  v6_pick=$(printf '::ffff:198.51.100.1 STREAM www.cloudflare.com\n2001:db8::1 STREAM \n' | awk '$1 ~ /:/ && $1 !~ /^::ffff:/ {print $1; exit}')
  v6_only_mapped=$(printf '::ffff:198.51.100.1 STREAM www.cloudflare.com\n' | awk '$1 ~ /:/ && $1 !~ /^::ffff:/ {print $1; exit}')
  trace_mapped=$(printf 'warp=on\nip=::ffff:198.51.100.1\n')
  trace_pure=$(printf 'warp=on\nip=2001:db8::1\n')
  if [ "$v6_pick" = "2001:db8::1" ] && [ -z "$v6_only_mapped" ] && \
     ! { grep -q '^ip=.*:' <<<"$trace_mapped" && ! grep -qi '^ip=::ffff:' <<<"$trace_mapped"; } && \
     { grep -q '^ip=.*:' <<<"$trace_pure" && ! grep -qi '^ip=::ffff:' <<<"$trace_pure"; }; then
    ok "C3: IPv6 映射地址 (::ffff:) 过滤逻辑正确跳过 mapped、保留纯 IPv6"
  else
    bad "C3: ::ffff: 样本过滤逻辑异常 ($v6_pick / $v6_only_mapped)"
  fi
else
  bad "C3: warp-watchdog.sh.tpl 或 verify-skyline.sh 缺少 ^::ffff: 过滤"
fi

# C4: drop-fallback / set-static-socks / rotate-secrets 均调用 resolve_params
if grep -q 'resolve_params' tools/drop-fallback.sh && \
   grep -q 'resolve_params' tools/set-static-socks.sh && \
   grep -q 'resolve_params' tools/rotate-secrets.sh; then
  ok "C4: drop-fallback / set-static-socks / rotate-secrets 均调用 resolve_params"
else
  bad "C4: 存在未调用 resolve_params 的维护工具"
fi

# D1 静态结构断言（有 git 时下方另有完整临时仓历史删文件端到端测试）
grep -q "startswith('diff --git ')" scripts/scan-secrets.sh && grep -q "startswith('--- a/')" scripts/scan-secrets.sh && \
  ok "D1: scan-secrets.sh 在 diff --git 重置并在 --- a/ 保留删除文件名" || bad "D1: scan-secrets.sh 缺少删文件追踪"

# D2: warp-watchdog.service 含 TimeoutStartSec=180
grep -qx 'TimeoutStartSec=180' "$T/r1/etc/systemd/system/warp-watchdog.service" && \
  ok "D2: warp-watchdog.service 含 TimeoutStartSec=180" || bad "D2: warp-watchdog.service 缺少 TimeoutStartSec=180"

# D3: 4 个维护工具统一拦截 sing-box check deprecated 警告
if grep -q 'grep -qi deprecated' tools/salamander.sh && \
   grep -q 'grep -qi deprecated' tools/drop-fallback.sh && \
   grep -q 'grep -qi deprecated' tools/set-static-socks.sh && \
   grep -q 'grep -qi deprecated' tools/switch-reality-dest.sh; then
  ok "D3: salamander / drop-fallback / set-static-socks / switch-reality-dest 均有 deprecated 门禁"
else
  bad "D3: 维护工具缺少 deprecated 门禁"
fi

echo "== v2.2.0 回归 (RPS_TUNE)"
for f in etc/sysctl.d/99-skyline-rps.conf usr/local/sbin/skyline-rps.sh etc/systemd/system/skyline-rps.service; do
  [ ! -e "$T/r1/$f" ] && ok "默认(RPS_TUNE=0): 无 $f" || bad "默认不应渲染 $f"
done
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-rps-tune --render-dir "$T/rps0" >/dev/null 2>&1
diff -r "$T/gw0" "$T/rps0" >/dev/null && ok "--no-rps-tune = 默认渲染（逐字节一致）" || bad "--no-rps-tune 渲染与默认不同"
# shellcheck disable=SC2086
env $FIXWS ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --rps-tune --render-dir "$T/rps1" >"$T/orps" 2>&1 && ok "dry-run: --rps-tune" || { bad "dry-run: --rps-tune"; tail -8 "$T/orps"; }
rps_diff=$(diff -rq "$T/gw0" "$T/rps1" 2>&1)
if [ "$(grep -c . <<<"$rps_diff")" = 3 ] && \
   grep -q "Only in $T/rps1/etc/sysctl.d: 99-skyline-rps.conf" <<<"$rps_diff" && \
   grep -q "Only in $T/rps1/usr/local/sbin: skyline-rps.sh" <<<"$rps_diff" && \
   grep -q "Only in $T/rps1/etc/systemd/system: skyline-rps.service" <<<"$rps_diff"; then
  ok "--rps-tune: 与默认相比仅多 3 个 RPS 文件（config.json/nftables 不变）"
else
  bad "--rps-tune 改动了其它文件: $rps_diff"
fi
bash -n "$T/rps1/usr/local/sbin/skyline-rps.sh" && [ "$(stat -c %a "$T/rps1/usr/local/sbin/skyline-rps.sh")" = 700 ] && \
  ok "skyline-rps.sh 语法通过且权限 700" || bad "skyline-rps.sh 语法/权限异常"
grep -qx 'net.core.rps_sock_flow_entries=32768' "$T/rps1/etc/sysctl.d/99-skyline-rps.conf" && \
  grep -qx 'net.core.netdev_budget=600' "$T/rps1/etc/sysctl.d/99-skyline-rps.conf" && \
  grep -qx 'net.core.netdev_budget_usecs=4000' "$T/rps1/etc/sysctl.d/99-skyline-rps.conf" && \
  ok "99-skyline-rps.conf 内容正确" || bad "99-skyline-rps.conf 内容缺失"
grep -qx 'Type=oneshot' "$T/rps1/etc/systemd/system/skyline-rps.service" && \
  grep -qx 'RemainAfterExit=yes' "$T/rps1/etc/systemd/system/skyline-rps.service" && \
  grep -qx 'ExecStart=/usr/local/sbin/skyline-rps.sh apply' "$T/rps1/etc/systemd/system/skyline-rps.service" && \
  grep -qx 'ExecStop=/usr/local/sbin/skyline-rps.sh reset' "$T/rps1/etc/systemd/system/skyline-rps.service" && \
  ok "skyline-rps.service unit 配置正确" || bad "skyline-rps.service 内容缺失"
RPS_TUNE=2 ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --render-dir "$T/x" >/dev/null 2>&1 && \
  bad "RPS_TUNE=2 应被拒绝" || ok "RPS_TUNE 非 0|1 被拒绝"
grep -qE '^STATE_VARS=.* RPS_TUNE( |")' lib/common.sh && ok "RPS_TUNE 在 STATE_VARS" || bad "RPS_TUNE 未持久化"
# 掩码计算与归一化单元测试（含 2/4/8/31/32/36/64 核及 sysfs 前导零格式）
rps_math=$(bash -c '
  . "$1"
  set -e
  [ "$(cpu_mask_hex 0)" = "0" ]
  [ "$(cpu_mask_hex 2)" = "3" ]
  [ "$(cpu_mask_hex 4)" = "f" ]
  [ "$(cpu_mask_hex 8)" = "ff" ]
  [ "$(cpu_mask_hex 31)" = "7fffffff" ]
  [ "$(cpu_mask_hex 32)" = "ffffffff" ]
  [ "$(cpu_mask_hex 36)" = "f,ffffffff" ]
  [ "$(cpu_mask_hex 64)" = "ffffffff,ffffffff" ]
  [ "$(norm_mask "03")" = "3" ]
  [ "$(norm_mask "00000000")" = "0" ]
  [ "$(norm_mask "00000000,00000003")" = "3" ]
  [ "$(norm_mask "0000000f,ffffffff")" = "f,ffffffff" ]
  [ "$(norm_mask "0,00000000")" = "0" ]
  [ "$(norm_mask "1,3")" = "1,00000003" ]
  echo OK
' _ "$T/rps1/usr/local/sbin/skyline-rps.sh" 2>&1 || true)
[ "$rps_math" = OK ] && ok "cpu_mask_hex 与 norm_mask 单元测试（含 >32 核位图与 sysfs 归一化）通过" || bad "RPS 掩码单元测试失败: $rps_math"
grep -q 'cpus" -le 1' "$T/rps1/usr/local/sbin/skyline-rps.sh" && \
  grep -q 'qcnt" -ge "$cpus"' "$T/rps1/usr/local/sbin/skyline-rps.sh" && \
  grep -q 'FLOW_TOTAL / qcnt' "$T/rps1/usr/local/sbin/skyline-rps.sh" && \
  ok "skyline-rps.sh 含单核与多队列 RSS 跳过保护及均分 rps_flow_cnt" || bad "skyline-rps.sh 缺少防护逻辑"
if bash -n tools/apply-rps-tune.sh && tools/apply-rps-tune.sh --help >/dev/null 2>&1 && \
   grep -q 'resolve_params' tools/apply-rps-tune.sh && \
   grep -q 'require_managed_install' tools/apply-rps-tune.sh && \
   grep -q '/root/skyline-backup-rpstune-' tools/apply-rps-tune.sh && \
   ! grep -q 'skyline-box' tools/apply-rps-tune.sh; then
  ok "tools/apply-rps-tune.sh 语法/--help/安全约束/不重启代理 通过"
else
  bad "tools/apply-rps-tune.sh 检查失败"
fi
grep -q 'RPS_TUNE' verify-skyline.sh && grep -q 'skyline-rps\.service' verify-skyline.sh && \
  ok "verify-skyline.sh 含 RPS_TUNE 断言与 --infer 推断" || bad "verify-skyline.sh 缺 RPS_TUNE 检查"

echo "== v2.2.1 回归 (E1-E2 / F1-F2)"
e1_math=$(bash -c '
  . "$1"
  set -e
  [ "$(pow2_floor 32768)" = "32768" ]
  [ "$(pow2_floor 16384)" = "16384" ]
  [ "$(pow2_floor 10922)" = "8192" ]
  [ "$(pow2_floor 6553)" = "4096" ]
  [ "$(pow2_floor 5461)" = "4096" ]
  [ "$(pow2_floor 1)" = "1" ]
  [ "$(pow2_floor 0)" = "0" ]
  echo OK
' _ "$T/rps1/usr/local/sbin/skyline-rps.sh" 2>&1 || true)
[ "$e1_math" = OK ] && ok "E1: pow2_floor 32768/16384/10922/6553/5461/1/0" || bad "E1: pow2_floor 失败: $e1_math"
grep -q 'pow2_floor \$' "$T/rps1/usr/local/sbin/skyline-rps.sh" && \
  grep -q 'want_flow=\$(pow2_floor \$((FLOW_TOTAL / qcnt)))' "$T/rps1/usr/local/sbin/skyline-rps.sh" && \
  ok "E1: 渲染后的 skyline-rps.sh 实际调用 pow2_floor" || bad "E1: 脚本未调用 pow2_floor"
if ! grep -q 'skyline-rps\.sh status | head -1' deploy-skyline.sh && \
   grep -q 'if rps_tune_install "\$R"; then' deploy-skyline.sh; then
  ok "E2: deploy-skyline.sh 用 if rps_tune_install 且不再管道 status | head -1"
else
  bad "E2: deploy-skyline.sh 仍管道 status | head -1 或未用 if rps_tune_install"
fi
f1_fn=$(awk '/^rps_tune_install\(\)/{p=1} p{print} p && /^rps_tune_remove\(\)/{exit}' lib/common.sh)
if grep -q 'cmp -s' <<<"$f1_fn" && grep -q 'is-active' <<<"$f1_fn" && grep -q 'skyline-rps\.sh status' <<<"$f1_fn" && grep -q 'need_restart' <<<"$f1_fn"; then
  ok "F1: rps_tune_install 含 cmp -s / is-active / status 跳过无谓重启"
else
  bad "F1: rps_tune_install 缺少跳过重启逻辑"
fi
f2_reset=$(awk '
  /\[ "\$mode" = reset \]/ { inreset=1 }
  inreset && /q_ok/ { seen=1 }
  inreset && /reset to 0/ { if (seen) good=1; exit }
  END { exit (good ? 0 : 1) }
' templates/skyline-rps.sh.tpl && echo OK || echo BAD)
[ "$f2_reset" = OK ] && ok "F2: reset 分支先检查 q_ok 再输出 reset to 0" || bad "F2: reset 未按 q_ok 控制成功输出"
grep -q 'net\.core\.netdev_budget_usecs' verify-skyline.sh && \
  grep -q 'netdev_budget_usecs>=4000' verify-skyline.sh && \
  ok "F2: verify-skyline.sh 校验 net.core.netdev_budget_usecs>=4000" || bad "F2: verify 缺 netdev_budget_usecs"

echo "== v2.3.0 回归 (G1-G7 / H1-H4)"
grep -q 'cleanup_deploy()' deploy-skyline.sh && grep -q 'trap cleanup_deploy EXIT' deploy-skyline.sh && grep -q 'SUB_RESTART=0' deploy-skyline.sh && grep -q 'BOX_RESTART=0' deploy-skyline.sh && grep -q 'SUB_RESTART=1' deploy-skyline.sh && grep -q 'BOX_RESTART=0' deploy-skyline.sh && ok "G2: cleanup_deploy 与停服标志结构存在" || bad "G2: 停服恢复结构缺失"
awk '/^cleanup_deploy\(\)/,/^}/' deploy-skyline.sh > "$T/cleanup.fn"
g2_drill() {
  local log="$T/g2.log" bindir="$T/g2bin" sysd="$T/g2sys"
  rm -rf "$bindir" "$sysd" "$T/g2r"
  mkdir -p "$bindir"
  [ "$3" = 1 ] && mkdir -p "$sysd"
  printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$SKYLINE_SYSLOG"' 'exit 0' > "$bindir/systemctl"
  chmod +x "$bindir/systemctl"
  : > "$log"
  (
    export PATH="$bindir:$PATH" SKYLINE_SYSLOG="$log" SKYLINE_SYSTEMD_RUN="$sysd"
    # shellcheck disable=SC1091
    . "$T/cleanup.fn"
    export SUB_RESTART=$1
    export BOX_RESTART=$2
    R="$T/g2r"
    mkdir -p "$R"
    cleanup_deploy
  )
}
g2_drill 1 0 1
grep -qx 'start skyline-sub' "$T/g2.log" && ! grep -q 'skyline-box' "$T/g2.log" && [ ! -d "$T/g2r" ] && ok "G2: 仅 SUB_RESTART=1 时拉起 skyline-sub 并删除渲染目录" || bad "G2: SUB 标志演练失败"
g2_drill 0 1 1
grep -qx 'start skyline-box' "$T/g2.log" && ! grep -q 'skyline-sub' "$T/g2.log" && ok "G2: 仅 BOX_RESTART=1 时拉起 skyline-box" || bad "G2: BOX 标志演练失败"
g2_drill 0 0 1
[ ! -s "$T/g2.log" ] && [ ! -d "$T/g2r" ] && ok "G2: 标志为 0 时不拉起服务" || bad "G2: 标志 0 仍调用了 systemctl"
g2_drill 1 1 0
[ ! -s "$T/g2.log" ] && [ ! -d "$T/g2r" ] && ok "G2: 无 systemd 运行目录时不拉起，仍删除渲染目录" || bad "G2: 无 systemd 时行为不对"
rec=$(awk 'BEGIN{p=0} /^\[/{p=($0=="[recidive]")} p{print}' "$T/r1/etc/fail2ban/jail.d/skyline.local")
sshdsec=$(awk 'BEGIN{p=0} /^\[/{p=($0=="[sshd]")} p{print}' "$T/r1/etc/fail2ban/jail.d/skyline.local")
printf '%s\n' "$rec" | grep -q 'backend = auto' && printf '%s\n' "$rec" | grep -q 'logpath = /var/log/fail2ban.log' && ! printf '%s\n' "$rec" | grep -q 'backend = systemd' && printf '%s\n' "$sshdsec" | grep -q 'backend = systemd' && ok "G3: recidive backend=auto 且保留 logpath，sshd 仍为 systemd" || bad "G3: fail2ban recidive"
(
  # shellcheck disable=SC1091
  . lib/common.sh
  export CLASH_HEADER_NOTE='keep&and\slash'
  export NODE_NAME='n&m\x'
  printf '%s\n' 'h @@CLASH_HEADER_NOTE@@' '@@NODE_NAME@@' > "$T/psr.tpl"
  render_tpl "$T/psr.tpl"
) > "$T/psr.out"
grep -Fx 'h keep&and\slash' "$T/psr.out" && grep -Fx 'n&m\x' "$T/psr.out" && ! grep -q '@@' "$T/psr.out" && ok "G4: & 与反斜杠按字面量渲染且不回填占位符" || bad "G4: patsub_replacement"
port_case() {
  local rc=0
  (
    export SKYLINE_DIR="$T/ports"
    mkdir -p "$SKYLINE_DIR"
    # shellcheck disable=SC1091
    . lib/common.sh
    SERVER_IP=203.0.113.10
    SSH_PORT=40022
    HY2_PASSWORD=TESTPASSWORD
    eval "$2"
    resolve_params
  ) >/dev/null 2>&1 || rc=$?
  if [ "$1" = die ]; then [ "$rc" -ne 0 ]; else [ "$rc" -eq 0 ]; fi
}
port_case die 'HY2_PASSWORD="a@b"' && port_case die 'HY2_PASSWORD="a&b"' && port_case die 'HY2_PASSWORD="a\"b"' && port_case die 'HY2_PASSWORD="a b"' && port_case die 'SALAMANDER_PASSWORD="a/b"' && port_case ok 'HY2_PASSWORD=abcDEF123-_' && port_case ok 'HY2_PASSWORD=0123456789abcdef' && ok "G4: 非法口令被拒绝，常规口令放行" || bad "G4: 口令校验"
g5r="$T/g5r"; g5bin="$T/g5bin/skyline-fq-tune.sh"; g5unit="$T/g5unit/skyline-fq-tune.service"
mkdir -p "$g5r/usr/local/sbin" "$g5r/etc/systemd/system" "$(dirname "$g5bin")" "$(dirname "$g5unit")" "$T/g5path"
printf '%s\n' '#!/bin/bash' 'exit 0' > "$g5r/usr/local/sbin/skyline-fq-tune.sh"
printf '%s\n' '[Service]' 'ExecStart=/bin/true' > "$g5r/etc/systemd/system/skyline-fq-tune.service"
cp "$g5r/usr/local/sbin/skyline-fq-tune.sh" "$g5bin"
cp "$g5r/etc/systemd/system/skyline-fq-tune.service" "$g5unit"
chmod +x "$g5bin" "$g5r/usr/local/sbin/skyline-fq-tune.sh"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$SKYLINE_SYSLOG"' 'exit 0' > "$T/g5path/systemctl"
chmod +x "$T/g5path/systemctl"
(
  export PATH="$T/g5path:$PATH" SKYLINE_SYSLOG="$T/g5.log" SKYLINE_FQ_BIN="$g5bin" SKYLINE_FQ_UNIT="$g5unit"
  # shellcheck disable=SC1091
  . lib/common.sh
  : > "$SKYLINE_SYSLOG"
  fq_tune_install "$g5r"
)
grep -q '^enable ' "$T/g5.log" && ! grep -q '^restart ' "$T/g5.log" && ok "G5: 内容未变且健康时跳过 restart" || bad "G5: 健康时仍 restart"
printf '%s\n' '#!/bin/bash' 'echo changed' 'exit 0' > "$g5r/usr/local/sbin/skyline-fq-tune.sh"
chmod +x "$g5r/usr/local/sbin/skyline-fq-tune.sh"
(
  export PATH="$T/g5path:$PATH" SKYLINE_SYSLOG="$T/g5b.log" SKYLINE_FQ_BIN="$g5bin" SKYLINE_FQ_UNIT="$g5unit"
  # shellcheck disable=SC1091
  . lib/common.sh
  : > "$SKYLINE_SYSLOG"
  fq_tune_install "$g5r"
)
grep -q '^restart ' "$T/g5b.log" && ok "G5: 内容变化时执行 restart" || bad "G5: 变化时没有 restart"
grep -q 'SKYLINE_FQ_BIN:-/usr/local/sbin/skyline-fq-tune.sh' lib/common.sh && grep -q 'need_restart' lib/common.sh && ! grep -q 'status | tail' deploy-skyline.sh tools/apply-fq-tune.sh && grep -q 'tail -1 <<<' deploy-skyline.sh && ok "G5: 幂等重启与 here-string 状态行" || bad "G5: fq 安装逻辑"
(
  # shellcheck disable=SC1091
  . lib/common.sh
  [[ " $SECRET_VARS " == *" CLEAN_LANDING "* ]] && [[ " $STATE_VARS " != *" CLEAN_LANDING "* ]] && [[ " $STATE_VARS " != *" WS_BACKEND "* ]]
) && ok "G6/H2: CLEAN_LANDING 在 SECRET_VARS，STATE_VARS 不含 CLEAN_LANDING / WS_BACKEND" || bad "G6/H2: 变量分类"
(
  export SKYLINE_DIR="$T/g6"
  mkdir -p "$SKYLINE_DIR"
  # shellcheck disable=SC1091
  . lib/common.sh
  CLEAN_LANDING='socks5://u:pw@198.51.100.7:1080'
  save_state
  ! grep -q 'CLEAN_LANDING' "$STATE_FILE" && grep -q 'CLEAN_LANDING' "$SECRETS_FILE"
) && ok "G6: 保存后 CLEAN_LANDING 只进 secrets" || bad "G6: save_state"
(
  export SKYLINE_DIR="$T/g6b"
  mkdir -p "$SKYLINE_DIR"
  # shellcheck disable=SC1091
  . lib/common.sh
  printf '%s\n' 'CLEAN_LANDING=socks5://legacy:pw@198.51.100.1:1080' > "$STATE_FILE"
  printf '%s\n' 'HY2_PASSWORD=TESTPASSWORD' > "$SECRETS_FILE"
  unset CLEAN_LANDING
  load_state
  [ "$CLEAN_LANDING" = 'socks5://legacy:pw@198.51.100.1:1080' ]
) && ok "G6: 旧 state.env 的非空 CLEAN_LANDING 在 secrets 为空时保留" || bad "G6: 旧值回退"
(
  # shellcheck disable=SC1091
  . lib/common.sh
  CLEAN_LANDING='socks5://user:p/a@198.51.100.7:1080'
  printf '%s\n' "see $CLEAN_LANDING" | mask_text
) > "$T/mask.out"
grep -q '<CLEAN_LANDING>' "$T/mask.out" && ! grep -q 'p/a' "$T/mask.out" && ok "G6: CLEAN_LANDING 按字面量脱敏" || bad "G6: mask"
grep -q 'install -d -m 700 "$SKYLINE_DIR"' deploy-skyline.sh && ! grep -q 'chmod 755 "$SKYLINE_DIR"' deploy-skyline.sh && ok "G6: SKYLINE_DIR 为 700" || bad "G6: 目录权限"
jq -e '[.route.rules[] | select((.domain_suffix // []) | index("claude.ai"))] as $rs | ($rs|length) >= 2 and $rs[0].network=="udp" and $rs[0].action=="reject" and $rs[1].network=="tcp" and $rs[1].outbound=="static-socks"' "$T/r4/usr/local/etc/sing-box/config.json" >/dev/null && ok "G6: static-socks 先拒 UDP 再转 TCP" || bad "G6: static-socks 规则顺序"
port_case die 'WS_BACKUP_MODE=quick; WS_PORT=22' && port_case die 'WS_BACKUP_MODE=quick; WS_PORT=443' && port_case die 'WS_BACKUP_MODE=quick; WS_PORT=40022' && port_case die 'WS_BACKUP_MODE=quick; WS_PORT=40000' && port_case die 'WS_BACKUP_MODE=quick; REALITY_ENABLE=1; REALITY_PORT=8443; WS_PORT=8443' && port_case die 'WS_BACKUP_MODE=quick; WS_PORT=18080; EXTRA_TCP_PORTS=18080' && port_case die 'WS_BACKUP_MODE=quick; WS_PORT=9527; SPEEDTEST_PORT=9527' && port_case die 'SPEEDTEST_PORT=22' && port_case die 'SPEEDTEST_PORT=40000' && port_case die 'SALAMANDER_PORT=9443; SPEEDTEST_PORT=9443' && port_case die 'HOP_RANGE=25000-29999; SPEEDTEST_PORT=26000' && port_case ok 'WS_BACKUP_MODE=quick; WS_PORT=18081; WS_UUID=11111111-2222-3333-4444-555555555555; WS_PATH=/wsbak; SPEEDTEST_PORT=9527; HOP_RANGE=25000-29999' && ok "G7: WS_PORT / SPEEDTEST_PORT / HOP_RANGE 冲突矩阵" || bad "G7: 端口冲突矩阵"
for u in skyline-fq-tune.service skyline-rps.service skyline-route-monitor.timer skyline-route-monitor.service skyline-sub.service skyline-cert-check.timer skyline-cert-check.service warp-watchdog.timer warp-watchdog.service skyline-ws.service skyline-quick.service; do
  grep -q "$u" tools/rollback.sh || { bad "G7: rollback 未覆盖 $u"; break; }
done
grep -q 'systemctl disable --now' tools/rollback.sh && ok "G7: rollback 先停用新建单元" || bad "G7: rollback 停用逻辑"
grep -q '不含 reality-in' scripts/test-container.sh && grep -q '回滚后 skyline-box 继续运行' scripts/test-container.sh && grep -q 'ss -Hltnp' scripts/test-container.sh && ! grep -q 'sing-box-reality/config.json' scripts/test-container.sh && ok "G7: 容器回滚定位改为首个不含 reality-in 的备份" || bad "G7: test-container 阶段7"
! grep -qiE 'openai|chatgpt|oaistatic|oaiusercontent' tools/gen-ai-ips.sh && grep -q 'api.anthropic.com' tools/gen-ai-ips.sh && ok "H2: gen-ai-ips 不再包含 OpenAI 域名" || bad "H2: OpenAI 域名仍在"
gwarn=$(bash tools/gen-ai-ips.sh --print 2>&1 || true)
grep -q '已弃用/实验性、不推荐' <<<"$gwarn" && grep -q 'Anycast' <<<"$gwarn" && ok "H2: gen-ai-ips 运行时输出弃用警示" || bad "H2: 缺少弃用警示"
SKYLINE_DIR="$T/wsempty" ./tools/ws-backup.sh --mode quick --render-dir "$T/wsr" --backend nope >/dev/null 2>"$T/ws.err" || true
grep -q '只能是 main|sidecar' "$T/ws.err" && ok "H2: --backend 只接受 main|sidecar" || bad "H2: backend 校验"
(
  # shellcheck disable=SC1091
  . lib/common.sh
  [ "$(warp_pinned_deb_sha256 noble)" = "$WARP_DEB_SHA256_AMD64" ] && [ -z "$(warp_pinned_deb_sha256 jammy)" ] && [ -z "$(warp_pinned_deb_sha256 bookworm)" ]
) && grep -q '目前仅钉死 Ubuntu 24.04 (noble) 的 WARP deb sha256' deploy-skyline.sh && ! grep -F 'if [ "$OS_CODENAME" = noble ]' deploy-skyline.sh && ok "H3: 非 noble 未钉死 sha256 时拒绝安装 WARP" || bad "H3: WARP sha 契约"
(
  # shellcheck disable=SC1091
  . lib/common.sh
  u='11111111-2222-3333-4444-555555555555'
  jq -n --arg u "$u" '{mode:"domain",port:18080,uuid:$u,path:"/wsbak"}' > "$T/ws-state.json"
  mapfile -t ws < <(infer_ws_snapshot "" "$T/ws-state.json")
  [ "${ws[0]}" = domain ] && [ "${ws[1]}" = 18080 ] && [ "${ws[2]}" = "$u" ] && [ "${ws[3]}" = /wsbak ]
  mapfile -t ws0 < <(infer_ws_snapshot "$T/nope.json" "")
  [ "${ws0[0]}" = off ]
  jq -n --arg u "$u" '{inbounds:[{tag:"ws-backup",type:"vless",listen_port:18081,users:[{uuid:$u}],transport:{type:"ws",path:"/fromcfg"}}]}' > "$T/ws-in.json"
  mapfile -t ws1 < <(infer_ws_snapshot "$T/ws-in.json" "")
  [ "${ws1[0]}" = quick ] && [ "${ws1[1]}" = 18081 ] && [ "${ws1[3]}" = /fromcfg ]
  jq -n '{route:{rules:[{network:"udp",port:443,action:"reject"}]}}' > "$T/q-global.json"
  jq -n '{route:{rules:[{domain_suffix:["google.com"],network:"udp",port:443,action:"reject"}]}}' > "$T/q-google.json"
  jq -n '{route:{rules:[]}}' > "$T/q-off.json"
  [ "$(infer_quic_reject "$T/q-global.json")" = global ] && [ "$(infer_quic_reject "$T/q-google.json")" = google ] && [ "$(infer_quic_reject "$T/q-off.json")" = off ]
  jq -n '{route:{rules:[{ip_version:6,action:"reject"}]},outbounds:[]}' > "$T/v6.json"
  jq -n '{route:{rules:[]},outbounds:[{tag:"direct",domain_resolver:{strategy:"ipv4_only"}}]}' > "$T/v6b.json"
  jq -n '{route:{rules:[]},outbounds:[{tag:"direct"}]}' > "$T/v6off.json"
  [ "$(infer_ipv4_only_direct "$T/v6.json")" = on ] && [ "$(infer_ipv4_only_direct "$T/v6b.json")" = on ] && [ "$(infer_ipv4_only_direct "$T/v6off.json")" = off ]
  jq -n --arg u "$u" '{route:{rules:[{domain_suffix:["gemini.google.com"],network:"tcp",outbound:"warp-v6"},{domain_suffix:["google.com"],network:"tcp",outbound:"warp"},{domain_suffix:["translate.google.com"],network:"tcp",outbound:"landing"}]},outbounds:[{tag:"landing",type:"socks",server:"198.51.100.7",server_port:1080,username:"user",password:"p/a"}]}' > "$T/ex.json"
  [ "$(infer_tcp_outbound "$T/ex.json" gemini.google.com)" = warp-v6 ]
  [ "$(infer_tcp_outbound "$T/ex.json" google.com)" = warp ]
  [ "$(infer_tcp_outbound "$T/ex.json" translate.google.com)" = landing ]
  [ "$(infer_clean_landing "$T/ex.json")" = 'socks5://user:p/a@198.51.100.7:1080' ]
  if jq -e '[.route.rules[]? | select(((.domain_suffix // []) | index("translate.google.com")) or ((.domain // []) | index("translate.google.com")))] | length > 0' "$T/q-off.json" >/dev/null; then exit 1; fi
) && ok "H4: WS / QUIC / IPv4 / 分层出口 / CLEAN_LANDING 离线反推" || bad "H4: 反推"
acme="$T/r1/etc/logrotate.d/skyline-acme"
grep -q '/var/log/acme-renew.log' "$acme" && grep -q 'weekly' "$acme" && grep -q 'rotate 4' "$acme" && grep -q 'size 5M' "$acme" && grep -q 'compress' "$acme" && grep -q 'missingok' "$acme" && grep -q 'notifempty' "$acme" && grep -q 'copytruncate' "$acme" && grep -q 'logrotate-skyline-acme.tpl' lib/common.sh && grep -q '/etc/logrotate.d/skyline-acme' deploy-skyline.sh && ok "H4: acme 日志轮转已渲染并接入安装" || bad "H4: logrotate"
(
  # shellcheck disable=SC1091
  . config/versions.env
  [ "$MIHOMO_VERSION" = 1.19.34 ] && [[ "$MIHOMO_URL_AMD64" == *v1.19.34/mihomo-linux-amd64-v1.19.34.gz ]] && [[ "$MIHOMO_GZ_SHA256_AMD64" =~ ^[0-9a-f]{64}$ ]]
) && [ -f .github/workflows/ci.yml ] && grep -q 'ubuntu-24.04' .github/workflows/ci.yml && ok "H1: mihomo 钉死与 CI workflow" || bad "H1: versions 或 CI"

echo "== 脱敏扫描(仅工作树)"
scripts/scan-secrets.sh --tree-only >"$T/scan" 2>&1 && ok "scan-secrets 通过" || { bad "scan-secrets"; cat "$T/scan"; }

echo "== 脱敏扫描器回归（隔离的临时仓库；防止 hit/FAIL 丢在管道子 shell 里导致泄露放行）"
if command -v git >/dev/null; then
  R="$T/scanrepo"; mkdir -p "$R/scripts"; cp scripts/scan-secrets.sh "$R/scripts/"
  ( cd "$R" && git init -q && git config user.name t && git config user.email t@example.invalid && printf '.scan-extra\n' >.gitignore \
    && echo "示例 203.0.113.10" >ok.txt && git add -A && git commit -qm init ) >/dev/null 2>&1
  SS() { "$R/scripts/scan-secrets.sh" "$@" >"$T/ss" 2>&1; echo $?; }
  IPA="45.67.89.$((5*2))"; IPB="45.67.89.$((5*2+1))"   # 运行时拼出非白名单测试 IP，避免本文件自身触发扫描
  [ "$(SS --tree-only)" = 0 ] && ok "扫描器: 干净工作树 → 0" || { bad "扫描器: 干净工作树应为 0"; cat "$T/ss"; }
  echo "leak $IPA" >"$R/leak.txt"
  [ "$(SS --tree-only)" = 1 ] && ok "扫描器: 未跟踪文件含非白名单 IP → 1" || bad "扫描器: 工作树 IP 泄露未被判失败"
  rm -f "$R/leak.txt"; printf 'zz-secret-literal.example\n' >"$R/.scan-extra"; echo "host zz-secret-literal.example" >"$R/leak2.txt"
  [ "$(SS --tree-only)" = 1 ] && ok "扫描器: .scan-extra 字面量 → 1" || bad "扫描器: .scan-extra 字面量未被判失败"
  grep -q 'zz-secret-literal' "$T/ss" && bad "扫描器输出泄露了 .scan-extra 字面量" || ok "扫描器: 字面量在输出中已隐藏"
  rm -f "$R/leak2.txt"
  [ "$(SS --tree-only)" = 0 ] && ok "扫描器: 删除泄露文件后 → 0" || { bad "扫描器: 清理后应为 0"; cat "$T/ss"; }
  [ "$(SS)" = 0 ] && ok "扫描器: 干净历史 → 0" || { bad "扫描器: 干净历史应为 0"; cat "$T/ss"; }
  ( cd "$R" && echo "x $IPA" >h.txt && git add h.txt && git commit -qm h && git rm -q h.txt && git commit -qm rm ) >/dev/null 2>&1
  [ "$(SS)" = 1 ] && ok "扫描器: 历史中的 IP（文件已删）→ 1" || bad "扫描器: 历史 IP 泄露未被判失败"
  [ "$(SS --range HEAD~1..HEAD)" = 1 ] && ok "扫描器: --range 覆盖删除该行的提交 → 1" || bad "扫描器: --range 未发现"
  [ "$(SS --tree-only)" = 0 ] && ok "扫描器: --tree-only 不看历史 → 0" || bad "扫描器: --tree-only 不应看历史"
  ( cd "$R" && git commit -q --allow-empty -m "note zz-secret-literal.example" ) >/dev/null 2>&1
  [ "$(SS --range HEAD~1..HEAD)" = 1 ] && ok "扫描器: 提交信息含 .scan-extra 字面量 → 1" || bad "扫描器: 提交信息未被扫描"
  ( cd "$R" && git commit -q --allow-empty -m "note $IPB" ) >/dev/null 2>&1
  [ "$(SS --range HEAD~1..HEAD)" = 1 ] && ok "扫描器: 提交信息含 IP → 1" || bad "扫描器: 提交信息 IP 未被扫描"
  ( cd "$R" && git checkout -q -b s && echo k >a.pem && git add -f a.pem && git commit -qm k && git rm -q a.pem && git commit -qm d ) >/dev/null 2>&1
  [ "$(SS --range HEAD~2..HEAD)" = 1 ] && ok "扫描器: 历史中的敏感文件名 → 1" || bad "扫描器: 历史敏感文件名未判失败"
  RD1="$T/scanrepo-d1"; mkdir -p "$RD1/scripts" "$RD1/config"; cp scripts/scan-secrets.sh "$RD1/scripts/"
  ( cd "$RD1" && git init -q && git config user.name t && git config user.email t@example.invalid \
    && echo "VER=1" >config/versions.env && echo "keep $IPB" >del-secret.txt \
    && git add -A && git commit -qm init \
    && echo "VER=2" >config/versions.env && git rm -q del-secret.txt && git add config/versions.env && git commit -qm "update versions and drop del-secret" ) >/dev/null 2>&1
  d1_rc=0; "$RD1/scripts/scan-secrets.sh" --range HEAD~1..HEAD >"$T/ssd1" 2>&1 || d1_rc=$?
  [ "$d1_rc" = 1 ] && ok "扫描器(D1): config/versions.env 之后删除的文件敏感历史行不漏扫 → 1" || { bad "扫描器(D1): 删除文件历史敏感行被 cur_file 串台漏扫"; cat "$T/ssd1"; }
else skip "git 缺失"; fi

echo "== 结果: PASS=$P FAIL=$F SKIP=$S"
[ $F -eq 0 ]
