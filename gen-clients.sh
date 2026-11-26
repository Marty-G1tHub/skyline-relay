#!/usr/bin/env bash
# 生成客户端配置：OpenClash(Mihomo) yaml + NetProxy(sing-box) 节点 json + hysteria2 分享链接。
# 在服务器上直接跑会自动读 /root/skyline/state.env 与 secrets；在别处跑则用参数/环境变量提供。
#   ./gen-clients.sh --out ./clients
#   ./gen-clients.sh --server-ip 203.0.113.10 --hy2-password XXXX --out ./clients
#   ./gen-clients.sh --publish /var/lib/skyline-sub --quiet        # 供订阅端点使用（deploy-skyline.sh 自动调用）
#   ./gen-clients.sh --provider MyVPS --up-mbps 300 --down-mbps 300   # 节点名加前缀 + 多出 MyVPS.yaml/.json/-hy2.txt 交付副本
#   RITHMIC_PIN=1（state.env）时另出电脑行情优化版 openclash-rithmic.yaml（+ MyVPS-Rithmic.yaml）：独立 Rithmic select 组，规则指向该组；普通版与手机 json 不含 Rithmic 规则
#   带宽：--up-mbps/--down-mbps（或 state.env 的 UP_MBPS/DOWN_MBPS）；默认 0/0 = 都不写，客户端用 BBR（推荐）；>0 = Brutal 定速
#   跳跃间隔：--hop-interval 30（默认，必须是纯整数；旧的 20-60 字符串区间已废弃，会回落到 30）
#   OpenClash yaml 默认多出 url-test 自动测速组 <Provider>-AUTO（仅 HY2 节点，tolerance: 50，PROXY 首位；CLIENT_AUTO_GROUP=0 关）；REALITY_PQ_TEST=1 另加 X25519MLKEM768 测试节点
#   CLASH_LAYOUT=plain：yaml 节点名去掉 <Provider>- 前缀、组名 AUTO（仅 HY2 节点）、PQ 节点 -PQ；REALITY 基名 yaml/json/链接统一取 CLASH_REALITY_NAME（空=VLESS-REALITY，禁止无故写死 SKYLINE）
#   SALAMANDER_PORT 非空时另出冷备 openclash-salamander.yaml / singbox-salamander.json / hy2-salamander.txt（+ <Provider>-hy2-salamander.*）
# 不会改动你的路由器/手机；只产出文件（含密码，权限 600，已在 .gitignore 中）。
set -euo pipefail
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source=lib/common.sh
. ./lib/common.sh
# shellcheck source=lib/ws.sh
. ./lib/ws.sh

OUT="./out/clients"; PUBLISH=""; QUIET=0; VALIDATE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2;;
    --publish) PUBLISH="$2"; shift 2;;
    --quiet) QUIET=1; shift;;
    --no-validate) VALIDATE=0; shift;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --domain) DOMAIN="$2"; shift 2;;
    --hy2-port) HY2_PORT="$2"; shift 2;;
    --hy2-password) HY2_PASSWORD="$2"; shift 2;;
    --node-name) NODE_NAME="$2"; shift 2;;
    --up-mbps) UP_MBPS="$2"; shift 2;;
    --down-mbps) DOWN_MBPS="$2"; shift 2;;
    --hop-interval) HOP_INTERVAL="$2"; shift 2;;
    --provider) PROVIDER_NAME="$2"; shift 2;;
    -h|--help) sed -n '2,15p' "$0"; exit 0;;
    *) die "未知参数 $1";;
  esac
done
load_state
[ -n "${HY2_PASSWORD:-}" ] || die "缺少 HY2 密码：在服务器上运行（读取 $SECRETS_FILE），或传 --hy2-password"
[ -n "${SERVER_IP:-}" ] || die "缺少服务器 IP：传 --server-ip"
resolve_params
[[ "$UP_MBPS" =~ ^[0-9]+$ && "$DOWN_MBPS" =~ ^[0-9]+$ ]] || die "UP_MBPS/DOWN_MBPS 必须是非负整数（0 = 不写，客户端用 BBR）"
[[ -z "${PROVIDER_NAME:-}" || "$PROVIDER_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "PROVIDER_NAME 只允许字母数字 . _ -"
# 带宽：UP/DOWN 任一为 0 → 两个都不写（hysteria2 客户端未声明带宽时用 BBR，而不是 Brutal 定速）
if [ "$UP_MBPS" -gt 0 ] && [ "$DOWN_MBPS" -gt 0 ]; then
  CLASH_UP="up: \"${UP_MBPS} Mbps\""; CLASH_DOWN="down: \"${DOWN_MBPS} Mbps\""
  SB_UP="\"up_mbps\": ${UP_MBPS},"; SB_DOWN="\"down_mbps\": ${DOWN_MBPS},"
else CLASH_UP=""; CLASH_DOWN=""; SB_UP=""; SB_DOWN=""; fi
# 节点名前缀（PROVIDER_NAME 非空时）：<Provider>-<节点名>，多台服务器的节点一眼可分
BASE_NODE_NAME="$NODE_NAME"
[ -z "${PROVIDER_NAME:-}" ] || NODE_NAME="${PROVIDER_NAME}-${NODE_NAME}"

# 客户端“直连”域名规则：sslip.io 域名统一用 sslip.io 后缀（与历史交付一致），否则用证书域名本身
case "$DOMAIN" in *.sslip.io) SNI_DIRECT_RULE="sslip.io";; *) SNI_DIRECT_RULE="$DOMAIN";; esac
# AI 域名 UDP(QUIC) REJECT 规则（服务端同样会丢弃，这里是客户端兜底，让浏览器回落 TCP）
or_part=$(domains_list config/ai-domains.txt | awk '{printf "%s(DOMAIN-SUFFIX,%s)", (NR>1?",":""), $0}')
AI_CLASH_RULE="AND,((NETWORK,UDP),(OR,(${or_part}))),REJECT"
HY2_AUTHORITY="${HY2_PASSWORD}@${SERVER_IP}"
# 附加节点（不影响原节点/原订阅）：端口跳跃 HY2、REALITY(TCP ${REALITY_PORT:-443})
# 跳跃间隔必须是纯整数（默认 30）。禁止再写 hop-interval: "20-60"（NetProxy 等会导入失败）。
# 若仍收到区间值（旧参数/旧 state），与 resolve_params 一致，回落到 30。
if [[ "$HOP_INTERVAL" == *-* ]]; then
  HOP_INTERVAL=30
fi
CLASH_HOP_INTERVAL="$HOP_INTERVAL"; SB_HOP_MIN="${HOP_INTERVAL}s"; SB_HOP_MAX=""
# REALITY 基名：yaml / json / 分享链接共用。CLASH_REALITY_NAME 非空则用它（如 VLESS-REALITY-LA）；空 = VLESS-REALITY。
# 禁止无故写死 SKYLINE——地区/用途后缀必须显式设 CLASH_REALITY_NAME（或用户主动把 SKYLINE 写进该变量）。
# HY2 基名仍走 --node-name / NODE_NAME（默认 HY2-WARP，地区命名请显式改，如 HY2-LA-WARP）。
BASE_REALITY_NAME="${CLASH_REALITY_NAME:-VLESS-REALITY}"
HOP_NAME="${NODE_NAME}-HOP"; REALITY_NAME="${PROVIDER_NAME:+${PROVIDER_NAME}-}${BASE_REALITY_NAME}"
# OpenClash yaml 里的节点/组名（CLASH_LAYOUT）。json 与分享链接用上面的 NODE_NAME/HOP_NAME/REALITY_NAME（带 <Provider>- 前缀）。
#   classic（默认）: 与 json 同名；PQ 测试节点 <REALITY>-PQ-TEST；自动组 <Provider>-AUTO 仅含 HY2（主节点，其次 HOP）
#   plain        : 去掉 <Provider>- 前缀；REALITY/PQ 基名 = BASE_REALITY_NAME，PQ 节点 <该名>-PQ；自动组 AUTO 同样仅含 HY2（PROXY 手选列表顺序不变）
if [ "$CLASH_LAYOUT" = plain ]; then
  Y_NODE="$BASE_NODE_NAME"; Y_HOP="${BASE_NODE_NAME}-HOP"; Y_REALITY="$BASE_REALITY_NAME"; Y_PQ="${Y_REALITY}-PQ"; AUTO_NAME="AUTO"
else
  Y_NODE="$NODE_NAME"; Y_HOP="$HOP_NAME"; Y_REALITY="$REALITY_NAME"; Y_PQ="${REALITY_NAME}-PQ-TEST"; AUTO_NAME="${PROVIDER_NAME:+${PROVIDER_NAME}-}AUTO"
fi
CLASH_EXTRA_PROXIES=""; CLASH_EXTRA_NAMES=""; EXTRA_LINKS=""
if [ -n "${HOP_RANGE:-}" ]; then
  CLASH_EXTRA_PROXIES+="  - name: ${Y_HOP}
    type: hysteria2
    server: ${SERVER_IP}
    port: ${HY2_PORT}
    ports: ${HOP_RANGE}
    hop-interval: ${CLASH_HOP_INTERVAL}
    password: \"${HY2_PASSWORD}\"
    sni: ${DOMAIN}
    alpn:
      - h3
    skip-cert-verify: false
${CLASH_UP:+    ${CLASH_UP}
}${CLASH_DOWN:+    ${CLASH_DOWN}
}"
  CLASH_EXTRA_NAMES+="      - ${Y_HOP}"$'\n'
  EXTRA_LINKS+="hysteria2://${HY2_AUTHORITY}:${HY2_PORT}/?sni=${DOMAIN}&alpn=h3&insecure=0&mport=${HOP_RANGE}#${HOP_NAME}"$'\n'
fi
# REALITY_CLIENT_PQ=1：主 REALITY 节点（OpenClash yaml）也开 X25519MLKEM768（mihomo 默认会剔除 MLKEM，ClientHello 与真 Chrome 不一致）。
# 只影响 yaml；json(sing-box 客户端无此开关) 与分享链接不变。默认 0 = 与旧版逐字节一致。
REALITY_YAML_PQ_LINE=""; [ "${REALITY_CLIENT_PQ:-0}" = 1 ] && REALITY_YAML_PQ_LINE="      support-x25519mlkem768: true"$'\n'
if [ "${REALITY_ENABLE:-0}" = 1 ]; then
  [ -n "${REALITY_UUID:-}" ] && [ -n "${REALITY_PUBLIC_KEY:-}" ] && [ -n "${REALITY_SHORT_ID:-}" ] || die "REALITY 已启用但缺少 REALITY_UUID/REALITY_PUBLIC_KEY/REALITY_SHORT_ID"
  CLASH_EXTRA_PROXIES+="  - name: ${Y_REALITY}
    type: vless
    server: ${SERVER_IP}
    port: ${REALITY_PORT:-443}
    uuid: ${REALITY_UUID}
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: ${REALITY_DEST}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${REALITY_PUBLIC_KEY}
      short-id: ${REALITY_SHORT_ID}
${REALITY_YAML_PQ_LINE}"
  CLASH_EXTRA_NAMES+="      - ${Y_REALITY}"$'\n'
  EXTRA_LINKS+="vless://${REALITY_UUID}@${SERVER_IP}:${REALITY_PORT:-443}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_DEST}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#${REALITY_NAME}"$'\n'
fi
# REALITY 后量子测试节点（REALITY_PQ_TEST=1，只进 OpenClash yaml）：同一 REALITY 入站，客户端开 X25519MLKEM768 混合密钥交换
# （mihomo reality-opts.support-x25519mlkem768；默认会剔除 MLKEM 以兼容旧服务端）。只在 PROXY 里手选、不进 AUTO（AUTO 仅含 HY2）；原节点不变。
# sing-box 客户端 / 分享链接没有对应开关，所以 json 与 hy2.txt 不加。服务端需 sing-box/Xray 的 REALITY 能处理 MLKEM（上线前实测握手）。
PQ_NAME="$Y_PQ"; PQ_ON=0; [ "${REALITY_PQ_TEST:-0}" = 1 ] && [ "${REALITY_ENABLE:-0}" = 1 ] && PQ_ON=1
if [ "$PQ_ON" = 1 ]; then
  CLASH_EXTRA_PROXIES+="  - name: ${PQ_NAME}
    type: vless
    server: ${SERVER_IP}
    port: ${REALITY_PORT:-443}
    uuid: ${REALITY_UUID}
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: ${REALITY_DEST}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${REALITY_PUBLIC_KEY}
      short-id: ${REALITY_SHORT_ID}
      support-x25519mlkem768: true
"
  CLASH_EXTRA_NAMES+="      - ${PQ_NAME}"$'\n'
fi
# 只包含认证通过且服务实例仍一致的节点，禁止静默发布旧隧道。
WS_ON=0
if ws_ready; then
  WS_ON=1; WS_NAME="${PROVIDER_NAME:+${PROVIDER_NAME}-}VLESS-WS"
  [ "$WS_MODE" != quick ] || WS_NAME+="-QUICK-TEMP"
  Y_WS="$WS_NAME"; [ "$CLASH_LAYOUT" != plain ] || Y_WS="${WS_NAME#"${PROVIDER_NAME:+${PROVIDER_NAME}-}"}"
  CLASH_EXTRA_PROXIES+="  - $(WS_NAME="$Y_WS" ws_mihomo)"$'\n'
  CLASH_EXTRA_NAMES+="      - ${Y_WS}"$'\n'
  ws_path_encoded=$(printf '%s' "$WS_PATH" | jq -sRr @uri)
  EXTRA_LINKS+="vless://${WS_UUID}@${WS_HOST}:443?encryption=none&security=tls&sni=${WS_HOST}&type=ws&host=${WS_HOST}&path=${ws_path_encoded}#${WS_NAME}"$'\n'
elif [ -e "$WS_DIR/state.json" ]; then
  warn "WS备用未就绪或实例已变化，已省略；请运行tools/ws-backup.sh --verify后重新生成订阅。"
fi
CLASH_EXTRA_PROXIES="${CLASH_EXTRA_PROXIES%$'\n'}"; CLASH_EXTRA_NAMES="${CLASH_EXTRA_NAMES%$'\n'}"
# 自动切换组（CLIENT_AUTO_GROUP=1，默认）：mihomo url-test，tolerance: 50；只纳入 HY2 节点（主节点在前，HOP 其次；不含 VLESS/REALITY/WS/PQ）。
# 放在 PROXY 选择组首位（新导入默认选它），原节点与手选不变。健康检查 URL 默认 http://www.gstatic.com/generate_204（定版模板）。
# 冷备单节点 yaml 不生成 AUTO。手机 NetProxy(sing-box) 订阅只接受节点，不放 urltest/selector；NetProxy 自带每组 Auto/<组名>。
CLASH_AUTO_NAME_LINE=""; CLASH_AUTO_GROUP=""; AUTO_MEMBERS=()
AUTO_MEMBERS+=("$Y_NODE")
[ -n "${HOP_RANGE:-}" ] && AUTO_MEMBERS+=("$Y_HOP")
if [ "${CLIENT_AUTO_GROUP:-1}" = 1 ] && [ "${#AUTO_MEMBERS[@]}" -ge 1 ]; then
  CLASH_AUTO_NAME_LINE="      - ${AUTO_NAME}"
  CLASH_AUTO_GROUP="  - name: ${AUTO_NAME}
    type: url-test
    url: ${CLIENT_HEALTH_URL}
    interval: ${CLIENT_HEALTH_INTERVAL}
    tolerance: 50
    proxies:"
  for m in "${AUTO_MEMBERS[@]}"; do CLASH_AUTO_GROUP+=$'\n'"      - ${m}"; done
fi
# RITHMIC_PIN=1（服务端已钉死 Rithmic/ATAS 直出，deploy-skyline.sh --rithmic-pin）时，额外产出电脑「行情优化版」openclash-rithmic.yaml：
#   独立 Rithmic 策略组（type: select，严禁 url-test / load-balance）：首位为经实测可用的直连出口（主 HY2），其次 DIRECT，再是其它 HY2（如 HOP）。
#   规则在禁 QUIC 之后、GEOSITE,google 之前，域名与官方裸 IP 网段均带 no-resolve，指向 Rithmic 组（不写死 PROXY）。
#   这些域名不进 fake-ip-filter（走 fake-ip → 按域名命中规则 → 由服务器解析）。
#   普通版 openclash.yaml 与 singbox.json（手机 NetProxy）永远不含 Rithmic/ATAS 规则或分组，与 RITHMIC_PIN=0 时逐字节一致。
CLASH_RITHMIC_RULES_OPT=""; CLASH_RITHMIC_GROUP_OPT=""
if [ "${RITHMIC_PIN:-0}" = 1 ]; then
  CLASH_RITHMIC_GROUP_OPT="  - name: Rithmic
    type: select
    proxies:
      - ${Y_NODE}
      - DIRECT"
  [ -n "${HOP_RANGE:-}" ] && CLASH_RITHMIC_GROUP_OPT+=$'\n'"      - ${Y_HOP}"
  CLASH_RITHMIC_RULES_OPT="  # 3. 专有业务精确分流：Rithmic / ATAS 走独立 select 组（服务器侧钉死本机直出），清单 config/direct-pin-*.txt"
  while read -r d; do CLASH_RITHMIC_RULES_OPT+=$'\n'"  - DOMAIN-SUFFIX,${d},Rithmic,no-resolve"; done < <(domains_list config/direct-pin-domains.txt)
  while read -r c; do CLASH_RITHMIC_RULES_OPT+=$'\n'"  - IP-CIDR,${c},Rithmic,no-resolve"; done < <(domains_list config/direct-pin-cidrs.txt)
fi
CLASH_RITHMIC_RULES=""; CLASH_RITHMIC_GROUP=""
CLASH_LOOP_RULES="  - IP-CIDR,${SERVER_IP}/32,DIRECT,no-resolve
  - DOMAIN-SUFFIX,sslip.io,DIRECT"
if [ "$SNI_DIRECT_RULE" != "sslip.io" ]; then
  CLASH_LOOP_RULES+=$'\n'"  - DOMAIN-SUFFIX,${SNI_DIRECT_RULE},DIRECT"
fi
if [ "${WS_ON:-0}" = 1 ]; then
  CLASH_LOOP_RULES+=$'\n'"  - DOMAIN,${WS_HOST},DIRECT"
fi
CLASH_FAKEIP_EXTRA=""
if [ "$SNI_DIRECT_RULE" != "sslip.io" ]; then
  # yaml 需要字面量双引号（如 - "+.example.com"），不是 shell 转义
  # shellcheck disable=SC2089
  printf -v CLASH_FAKEIP_EXTRA '    - "+.%s"' "$SNI_DIRECT_RULE"
fi
CLASH_OBFS=""; CLASH_OBFS_PW=""; CLASH_HEADER_NOTE=""; [ "$WS_ON" = 0 ] || [ "$WS_MODE" != quick ] || CLASH_HEADER_NOTE="# TEMP：临时测试隧道，无可用性保证；重启后必须重新核验并更新订阅。"; export CLASH_OBFS CLASH_OBFS_PW CLASH_HEADER_NOTE
# shellcheck disable=SC2090
export CLASH_AUTO_NAME_LINE CLASH_AUTO_GROUP HY2_AUTHORITY HY2_PASSWORD HY2_PORT SERVER_IP DOMAIN NODE_NAME CLASH_UP CLASH_DOWN SB_UP SB_DOWN SNI_DIRECT_RULE AI_CLASH_RULE CLASH_EXTRA_PROXIES CLASH_EXTRA_NAMES CLASH_RITHMIC_RULES CLASH_RITHMIC_GROUP CLASH_LOOP_RULES CLASH_FAKEIP_EXTRA

dest="${PUBLISH:-$OUT}"; mkdir -p "$dest"
umask 077
NODE_NAME="$Y_NODE" render_tpl templates/clients/openclash.yaml.tpl   > "$dest/openclash.yaml"
rm -f "$dest/openclash-rithmic.yaml"
if [ "${RITHMIC_PIN:-0}" = 1 ]; then
  NODE_NAME="$Y_NODE" CLASH_RITHMIC_RULES="$CLASH_RITHMIC_RULES_OPT" CLASH_RITHMIC_GROUP="$CLASH_RITHMIC_GROUP_OPT" \
    render_tpl templates/clients/openclash.yaml.tpl > "$dest/openclash-rithmic.yaml"
fi
render_tpl templates/clients/singbox-node.json.tpl > "$dest/singbox.json"
{ render_tpl templates/clients/hy2-link.txt.tpl; printf '%s' "$EXTRA_LINKS"; } > "$dest/hy2.txt"
base64 -w0 < "$dest/hy2.txt" > "$dest/hy2.b64"; echo >> "$dest/hy2.b64"

jq -e . "$dest/singbox.json" >/dev/null || die "singbox.json 不是合法 JSON"
if [ -n "${HOP_RANGE:-}" ] || [ "${REALITY_ENABLE:-0}" = 1 ]; then
  jq --arg hop "${HOP_RANGE:-}" --arg hopname "$HOP_NAME" --arg rname "$REALITY_NAME" --arg himin "$SB_HOP_MIN" --arg himax "$SB_HOP_MAX" \
     --arg uuid "${REALITY_UUID:-}" --arg pbk "${REALITY_PUBLIC_KEY:-}" --arg sid "${REALITY_SHORT_ID:-}" \
     --arg dest "${REALITY_DEST:-}" --arg ip "$SERVER_IP" --argjson rport "${REALITY_PORT:-443}" --argjson re "${REALITY_ENABLE:-0}" '
    (.outbounds[0]) as $b
    | .outbounds += (if $hop != "" then [$b | .tag = $hopname | .server_ports = [($hop | sub("-";":"))] | .hop_interval = $himin | (if $himax != "" then .hop_interval_max = $himax else . end)] else [] end)
    | .outbounds += (if $re == 1 then [{type:"vless",tag:$rname,server:$ip,server_port:$rport,uuid:$uuid,flow:"xtls-rprx-vision",
        tls:{enabled:true,server_name:$dest,utls:{enabled:true,fingerprint:"chrome"},reality:{enabled:true,public_key:$pbk,short_id:$sid}}}] else [] end)' \
     "$dest/singbox.json" > "$dest/singbox.json.new" && mv "$dest/singbox.json.new" "$dest/singbox.json"
fi
if [ "$WS_ON" = 1 ]; then
  ws_outbound > "$dest/.ws-outbound.json"
  jq --slurpfile ws "$dest/.ws-outbound.json" '.outbounds += $ws' "$dest/singbox.json" > "$dest/singbox.json.new"
  mv "$dest/singbox.json.new" "$dest/singbox.json"; rm -f "$dest/.ws-outbound.json"
fi
# HY2 + Salamander 冷备节点（只在本地交付目录生成；订阅端点 --publish 不发布）。服务端默认不启用：
# 先在 VPS 上 tools/salamander.sh --enable，再导入这些文件。单节点、不带跳跃（跳跃段只重定向到主 HY2 端口）。
SAL_FILES="openclash-salamander.yaml singbox-salamander.json hy2-salamander.txt"
for f in $SAL_FILES; do rm -f "$dest/$f"; done
if [ -n "${SALAMANDER_PORT:-}" ] && [ -n "${SALAMANDER_PASSWORD:-}" ] && [ -z "$PUBLISH" ]; then
  SAL_NAME="${NODE_NAME}-SALAMANDER-STANDBY"
  sal_note="# 【冷备 STANDBY】HY2 + Salamander 混淆节点（UDP ${SALAMANDER_PORT}）。服务端默认关闭：主节点被 QoS/封锁时，
# 先在 VPS 上运行 /root/skyline/kit/tools/salamander.sh --enable 打开，再导入本文件；不用时 --disable 关掉。"
  NODE_NAME="$SAL_NAME" HY2_PORT="$SALAMANDER_PORT" CLASH_EXTRA_PROXIES="" CLASH_EXTRA_NAMES="" CLASH_RITHMIC_RULES="" CLASH_RITHMIC_GROUP="" CLASH_AUTO_NAME_LINE="" CLASH_AUTO_GROUP="" \
    CLASH_OBFS="obfs: salamander" CLASH_OBFS_PW="obfs-password: \"${SALAMANDER_PASSWORD}\"" CLASH_HEADER_NOTE="$sal_note" \
    render_tpl templates/clients/openclash.yaml.tpl > "$dest/openclash-salamander.yaml"
  NODE_NAME="$SAL_NAME" HY2_PORT="$SALAMANDER_PORT" render_tpl templates/clients/singbox-node.json.tpl \
    | jq --arg pw "$SALAMANDER_PASSWORD" '.outbounds[0].obfs = {type:"salamander", password:$pw}' > "$dest/singbox-salamander.json"
  printf 'hysteria2://%s:%s/?sni=%s&alpn=h3&insecure=0&obfs=salamander&obfs-password=%s#%s\n' "$HY2_AUTHORITY" "$SALAMANDER_PORT" "$DOMAIN" "$SALAMANDER_PASSWORD" "$SAL_NAME" > "$dest/hy2-salamander.txt"
fi
SB=""; for c in "${SINGBOX_BIN:-}" sing-box /home/box/bin/sing-box; do [ -n "$c" ] && command -v "$c" >/dev/null 2>&1 && { SB="$c"; break; }; done
if [ "$VALIDATE" = 1 ] && [ -n "$SB" ]; then
  # sing-box check 需要完整配置：把节点套进最小 config 再校验
  for j in "$dest/singbox.json" "$dest/singbox-salamander.json"; do
    [ -f "$j" ] || continue
    td=$(mktemp -d); jq '{log:{level:"error"},outbounds:(.outbounds + [{type:"direct",tag:"direct"}]),route:(.route // {final:"direct"})}' "$j" > "$td/c.json"
    if "$SB" check -c "$td/c.json" >"$td/log" 2>&1; then [ $QUIET = 1 ] || log "sing-box check 校验通过$([ "$j" = "$dest/singbox.json" ] || echo ": $(basename "$j")")"; else cat "$td/log" >&2; rm -rf "$td"; die "sing-box check 校验失败: $(basename "$j")"; fi
    rm -rf "$td"
  done
fi
if [ "$VALIDATE" = 1 ]; then
  MIH=""; for c in "${MIHOMO_BIN:-}" mihomo /home/box/bin/mihomo; do [ -n "$c" ] && command -v "$c" >/dev/null 2>&1 && { MIH="$c"; break; }; done
  if [ -n "$MIH" ]; then
    for y in "$dest/openclash.yaml" "$dest/openclash-rithmic.yaml" "$dest/openclash-salamander.yaml"; do
      [ -f "$y" ] || continue
      td=$(mktemp -d); cp "$y" "$td/config.yaml"
      if "$MIH" -t -d "$td" -f "$td/config.yaml" >"$td/log" 2>&1; then [ $QUIET = 1 ] || log "mihomo -t 校验通过: $(basename "$y")"; else cat "$td/log" >&2; rm -rf "$td"; die "mihomo -t 校验失败: $(basename "$y")"; fi
      rm -rf "$td"
    done
  else [ $QUIET = 1 ] || warn "未找到 mihomo，跳过 yaml 校验"; fi
fi
# 交付副本：文件名直接标明服务商（--publish 订阅端点目录不加，端点只认固定文件名）
if [ -n "${PROVIDER_NAME:-}" ] && [ -z "$PUBLISH" ]; then
  cp "$dest/openclash.yaml" "$dest/${PROVIDER_NAME}.yaml"
  cp "$dest/singbox.json"   "$dest/${PROVIDER_NAME}.json"
  cp "$dest/hy2.txt"        "$dest/${PROVIDER_NAME}-hy2.txt"
  chmod 600 "$dest/${PROVIDER_NAME}.yaml" "$dest/${PROVIDER_NAME}.json" "$dest/${PROVIDER_NAME}-hy2.txt"
  rm -f "$dest/${PROVIDER_NAME}-Rithmic.yaml"
  if [ -f "$dest/openclash-rithmic.yaml" ]; then cp "$dest/openclash-rithmic.yaml" "$dest/${PROVIDER_NAME}-Rithmic.yaml"; chmod 600 "$dest/${PROVIDER_NAME}-Rithmic.yaml"; fi
  rm -f "$dest/${PROVIDER_NAME}-hy2-salamander.yaml" "$dest/${PROVIDER_NAME}-hy2-salamander.json" "$dest/${PROVIDER_NAME}-hy2-salamander.txt"
  if [ -f "$dest/openclash-salamander.yaml" ]; then
    cp "$dest/openclash-salamander.yaml" "$dest/${PROVIDER_NAME}-hy2-salamander.yaml"; cp "$dest/singbox-salamander.json" "$dest/${PROVIDER_NAME}-hy2-salamander.json"; cp "$dest/hy2-salamander.txt" "$dest/${PROVIDER_NAME}-hy2-salamander.txt"
    chmod 600 "$dest/${PROVIDER_NAME}-hy2-salamander."*
  fi
fi
chmod 600 "$dest"/openclash.yaml "$dest"/singbox.json "$dest"/hy2.txt "$dest"/hy2.b64
[ ! -f "$dest/openclash-rithmic.yaml" ] || chmod 600 "$dest/openclash-rithmic.yaml"
for f in $SAL_FILES; do [ ! -f "$dest/$f" ] || chmod 600 "$dest/$f"; done
if [ $QUIET = 0 ]; then
  log "已生成到 $dest/ :"
  log "  openclash.yaml  → OpenClash「配置文件」上传 / 订阅（普通版，无 Rithmic/ATAS 规则）"
  [ ! -f "$dest/openclash-rithmic.yaml" ] || log "  openclash-rithmic.yaml → 电脑行情优化版（独立 Rithmic select 组，规则指向该组，RITHMIC_PIN=1）"
  log "  singbox.json    → 手机 NetProxy 节点（sub add 订阅 或 手动导入；不含 Rithmic 规则）"
  log "  hy2.txt / hy2.b64 → hysteria2:// 分享链接（明文 / base64）"
  [ -z "${PROVIDER_NAME:-}" ] || [ -n "$PUBLISH" ] || log "  ${PROVIDER_NAME}.yaml / ${PROVIDER_NAME}.json / ${PROVIDER_NAME}-hy2.txt → 同内容的交付副本（文件名标明服务商）"
  [ -z "${PROVIDER_NAME:-}" ] || [ -n "$PUBLISH" ] || [ ! -f "$dest/openclash-rithmic.yaml" ] || log "  ${PROVIDER_NAME}-Rithmic.yaml → openclash-rithmic.yaml 的交付副本"
  [ ! -f "$dest/openclash-salamander.yaml" ] || log "  openclash-salamander.yaml / singbox-salamander.json / hy2-salamander.txt → HY2+Salamander 冷备节点（服务端默认关闭；先 tools/salamander.sh --enable）"
  log "含密码！勿提交 Git、勿发公共场合。"
fi
