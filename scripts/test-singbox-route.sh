#!/usr/bin/env bash
# 由 test-local.sh source：覆盖 sing-box 1.14.4 出口参数矩阵（不单独执行时依赖 ok/bad/T）。
: "${T:?}"
DRSB() { HY2_PASSWORD=fixedfixedfixedfixed WS_UUID=00000000-0000-4000-8000-000000000001 WS_PATH=/routepath12 \
  ./deploy-skyline.sh --dry-run --server-ip 203.0.113.10 --ssh-port 40022 --no-reality --no-hop --no-fallback --ws-backup off "$@"; }
CFG() { echo "$1/usr/local/etc/sing-box/config.json"; }

# 干净机默认
DRSB --ipv4-only-direct off --render-dir "$T/rt-clean" >"$T/rt-clean.log" 2>&1 && ok "dry-run: 干净机默认（ipv4-only off）" || { bad "干净机默认"; tail -5 "$T/rt-clean.log"; }
C=$(CFG "$T/rt-clean")
jq -e '.dns.strategy==null and .route.default_domain_resolver.server=="local" and (.route.default_domain_resolver|has("strategy")|not)' "$C" >/dev/null && ok "干净机: 不强制 ipv4_only" || bad "干净机 dns/resolver"
jq -e '[.route.rules[]|select(.ip_version==6 and .action=="reject")]|length==0' "$C" >/dev/null && ok "干净机: 无全局 IPv6 拒绝" || bad "干净机不应拒绝 IPv6"
jq -e '[.route.rules[]|select(.outbound=="warp-v6")]|length==0' "$C" >/dev/null && ok "干净机: Gemini/Google 不走 warp-v6" || bad "干净机误走 warp-v6"
scripts/check-rendered-singbox.sh "$C" && ok "sing-box check: 干净机默认" || bad "sing-box check: 干净机默认"

# 送中机方案 B
DRSB --gemini-exit warp-v6 --google-exit warp-v6 --translate-exit inherit --ipv4-only-direct on --quic-reject global --render-dir "$T/rt-b" >"$T/rt-b.log" 2>&1 && ok "dry-run: 送中机方案 B" || { bad "送中机方案 B"; tail -5 "$T/rt-b.log"; }
B=$(CFG "$T/rt-b")
jq -e '.dns.strategy=="ipv4_only" and .route.default_domain_resolver.strategy=="ipv4_only" and ([.outbounds[]|select(.tag=="direct")|.domain_resolver.strategy]==["ipv4_only"])' "$B" >/dev/null && ok "送中机: ipv4_only 写入 dns / default resolver / direct" || bad "送中机 ipv4_only 字段"
jq -e '[.route.rules[0].action=="sniff", (.route.rules[1].ip_is_private==true and .route.rules[1].no_drop==true), (.route.rules[2].network=="udp" and .route.rules[2].port==443 and .route.rules[2].no_drop==true)]|all' "$B" >/dev/null && ok "送中机: 路由头为 sniff → 私网拒绝 → 全局 UDP 443" || bad "送中机路由头"
jq -e '([.route.rules[]|select(.outbound=="warp-v6" and ((.domain_suffix // [])|index("gemini.google.com")))]|length>=1) and ([.route.rules[]|select(.action=="resolve" and .strategy=="prefer_ipv6" and ((.domain_suffix // [])|index("gemini.google.com")))]|length>=1)' "$B" >/dev/null && ok "送中机: Gemini prefer_ipv6 → warp-v6" || bad "送中机 Gemini 规则"
jq -e '([.route.rules[]|select(.outbound=="warp-v6" and ((.domain_suffix // [])|index("google.com")))]|length>=1)' "$B" >/dev/null && ok "送中机: 通用 Google → warp-v6" || bad "送中机 Google 规则"
# inherit：没有独立 translate 直出，且 translate 被 google.com 覆盖
jq -e '[.route.rules[]|select(((.domain_suffix // [])|index("translate.google.com")) and .outbound=="direct")]|length==0' "$B" >/dev/null && ok "送中机: 翻译 inherit，无独立 direct 规则" || bad "送中机翻译不应独立直出"
# Gemini 规则必须在通用 Google 之前
python3 - "$B" <<'PY' && ok "送中机: Gemini 规则排在通用 Google 之前，且遵循 udp reject → tcp prefer_ipv6 → tcp warp-v6" || bad "送中机规则顺序错误"
import json,sys
rules=json.load(open(sys.argv[1]))["route"]["rules"]
gi=next(i for i,r in enumerate(rules) if "gemini.google.com" in (r.get("domain_suffix") or []) and r.get("outbound")=="warp-v6")
go=next(i for i,r in enumerate(rules) if "google.com" in (r.get("domain_suffix") or []) and r.get("outbound")=="warp-v6")
if not gi<go: raise SystemExit(1)
for dom in ("gemini.google.com", "google.com"):
    u=next(i for i,r in enumerate(rules) if dom in (r.get("domain_suffix") or []) and r.get("network")=="udp" and r.get("action")=="reject")
    res=next(i for i,r in enumerate(rules) if dom in (r.get("domain_suffix") or []) and r.get("network")=="tcp" and r.get("action")=="resolve" and r.get("strategy")=="prefer_ipv6")
    tcp=next(i for i,r in enumerate(rules) if dom in (r.get("domain_suffix") or []) and r.get("network")=="tcp" and r.get("outbound")=="warp-v6")
    if not (u < res < tcp): raise SystemExit(1)
raise SystemExit(0)
PY
jq -e '([.route.rules[]|select(.outbound=="direct")|(.domain_suffix // [])[]]|index("rithmic.com")!=null) and ([.route.rules[]|select(.outbound=="direct" and has("ip_cidr"))|.ip_cidr|length]|max>=23)' "$B" >/dev/null && ok "送中机: Rithmic 23 网段 + 域名钉死 direct" || bad "送中机 Rithmic 钉死"
scripts/check-rendered-singbox.sh "$B" && ok "sing-box check: 送中机方案 B" || bad "sing-box check: 送中机方案 B"

# 带 REALITY + VLESS+WS
DRSB --with-reality --ws-backup quick --ipv4-only-direct on --render-dir "$T/rt-rw" >"$T/rt-rw.log" 2>&1 && ok "dry-run: 带 REALITY 与 VLESS+WS" || { bad "带 REALITY/WS"; tail -5 "$T/rt-rw.log"; }
RW=$(CFG "$T/rt-rw")
jq -e '[.inbounds[]|.tag]|index("hy2-in")!=null and index("ws-backup")!=null and index("reality-in")!=null' "$RW" >/dev/null && ok "入站同时含 HY2、WS、REALITY" || bad "组合入站缺失"
scripts/check-rendered-singbox.sh "$RW" && ok "sing-box check: REALITY+WS" || bad "sing-box check: REALITY+WS"

# clean-landing 合法
DRSB --translate-exit landing --clean-landing socks5://198.51.100.9:1080 --ipv4-only-direct on --render-dir "$T/rt-ld" >"$T/rt-ld.log" 2>&1 && ok "dry-run: --clean-landing 合法" || { bad "clean-landing 合法"; tail -5 "$T/rt-ld.log"; }
LD=$(CFG "$T/rt-ld")
jq -e '([.outbounds[]|select(.tag=="landing")|.server=="198.51.100.9" and .server_port==1080]|any) and ([.route.rules[]|select(.outbound=="landing" and ((.domain_suffix // [])|index("translate.google.com")))]|length>=1)' "$LD" >/dev/null && ok "翻译独立走 landing 出站" || bad "landing 出站/规则"
scripts/check-rendered-singbox.sh "$LD" && ok "sing-box check: clean-landing" || bad "sing-box check: clean-landing"

# 非法 landing 拒绝
DRSB --gemini-exit landing --ipv4-only-direct on --render-dir "$T/rt-bad" >"$T/rt-bad.log" 2>&1 && bad "缺 --clean-landing 应被拒绝" || ok "非法 landing：未提供 --clean-landing 时拒绝生成"

# 无 IPv6 兜底 on/off
DRSB --ipv4-only-direct on --render-dir "$T/rt-v4" >/dev/null 2>&1
jq -e '[.route.rules[]|select(.ip_version==6 and .action=="reject" and .no_drop==true)]|length>=1' "$(CFG "$T/rt-v4")" >/dev/null && ok "--ipv4-only-direct on: 插入 IPv6 拒绝（no_drop）" || bad "ipv4-only on 未拒绝 IPv6"
DRSB --ipv4-only-direct off --render-dir "$T/rt-v6" >/dev/null 2>&1
jq -e '[.route.rules[]|select(.ip_version==6 and .action=="reject")]|length==0' "$(CFG "$T/rt-v6")" >/dev/null && ok "--ipv4-only-direct off: 不拒绝 IPv6" || bad "ipv4-only off 仍拒绝 IPv6"

# 独立翻译 direct + 无 IPv6 兜底：翻译规则前有 IPv6 拒绝
DRSB --google-exit warp-v6 --gemini-exit warp-v6 --translate-exit direct --ipv4-only-direct on --render-dir "$T/rt-ta" >"$T/rt-ta.log" 2>&1 && ok "dry-run: 翻译独立 direct" || { bad "翻译独立 direct"; tail -5 "$T/rt-ta.log"; }
python3 - "$(CFG "$T/rt-ta")" <<'PY' && ok "独立翻译 direct 前有 IPv6 拒绝，且排在通用 Google 之前" || bad "独立翻译 IPv6 拒绝/顺序"
import json,sys
rules=json.load(open(sys.argv[1]))["route"]["rules"]
idx=[i for i,r in enumerate(rules) if "translate.google.com" in (r.get("domain_suffix") or [])]
if not idx: raise SystemExit(1)
first=idx[0]
r=rules[first]
if not (r.get("ip_version")==6 and r.get("action")=="reject" and r.get("no_drop") is True):
    raise SystemExit(1)
direct=next(i for i,r in enumerate(rules) if "translate.google.com" in (r.get("domain_suffix") or []) and r.get("outbound")=="direct")
google=next(i for i,r in enumerate(rules) if "google.com" in (r.get("domain_suffix") or []) and r.get("outbound")=="warp-v6")
raise SystemExit(0 if first<direct<google else 1)
PY
scripts/check-rendered-singbox.sh "$(CFG "$T/rt-ta")" && ok "sing-box check: 翻译独立 direct" || bad "sing-box check: 翻译独立 direct"

# quic-reject=google / off
DRSB --quic-reject google --ipv4-only-direct on --render-dir "$T/rt-qg" >/dev/null 2>&1
jq -e '[.route.rules[]|select(.network=="udp" and .port==443 and .action=="reject" and ((.domain_suffix // [])|index("google.com")))]|length>=1' "$(CFG "$T/rt-qg")" >/dev/null && \
  jq -e '[.route.rules[]|select(.network=="udp" and .port==443 and .action=="reject" and (has("domain_suffix")|not))]|length==0' "$(CFG "$T/rt-qg")" >/dev/null && ok "--quic-reject=google: 只拦 Google 全家 UDP 443" || bad "quic-reject google"
DRSB --quic-reject off --ipv4-only-direct on --render-dir "$T/rt-qo" >/dev/null 2>&1
jq -e '[.route.rules[]|select(.network=="udp" and .port==443)]|length==0' "$(CFG "$T/rt-qo")" >/dev/null && ok "--quic-reject=off: 无 UDP 443 拦截规则" || bad "quic-reject off"

# 词表计数：deepmind 完整名单
n=$(grep -vE '^\s*(#|$)' config/google-deepmind.txt | sed 's/[[:space:]]*#.*$//' | grep -c .)
[ "$n" -ge 49 ] && ok "google-deepmind 名单不少于 49 条（当前 $n）" || bad "google-deepmind 名单过短：$n"
