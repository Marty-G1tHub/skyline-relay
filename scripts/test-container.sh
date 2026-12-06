#!/usr/bin/env bash
# 在“全新 Ubuntu 24.04 + systemd”容器里完整跑一遍 deploy-skyline.sh（debootstrap + systemd-nspawn，需要 root）。
# 阶段：1 首次部署  2 重跑(必须“无改动”=幂等)  3 --close-ssh22  4 --with-subscription 端点冒烟  5 可选 WARP 安装试跑
# 容器自带独立网络命名空间（veth），所以容器内的 nftables/sshd 不会碰宿主机。
#
# 用法：sudo scripts/test-container.sh [--keep] [--with-warp-trial]
# 环境变量：
#   SKYLINE_TEST_ROOT   rootfs 目录（默认 /var/tmp/skyline-relay-rootfs）
#   SKYLINE_TEST_MIRROR Ubuntu 镜像（默认 https://archive.ubuntu.com/ubuntu；用 https 是为了能走 CONNECT 代理）
#   SKYLINE_TEST_PROXY  宿主机上可用的 HTTP(S) CONNECT 代理 host:port（如 127.0.0.1:8791）；没有则容器直连外网
# 局限：容器内通常打不通 UDP 443 / Cloudflare MASQUE，所以 WARP 注册必然失败（只验证到“钉死版本的 deb 能装上”）；
#       证书用 --skip-cert 的自签名；HY2 客户端端到端不测。
set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 1; }
KIT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
ROOT="${SKYLINE_TEST_ROOT:-/var/tmp/skyline-relay-rootfs}"; MIRROR="${SKYLINE_TEST_MIRROR:-https://archive.ubuntu.com/ubuntu}"
KEEP=0; WARP=0
for a in "$@"; do case "$a" in --keep) KEEP=1;; --with-warp-trial) WARP=1;; *) echo "未知参数 $a" >&2; exit 2;; esac; done
for c in debootstrap systemd-nspawn nsenter python3; do command -v "$c" >/dev/null || { echo "缺少 $c" >&2; exit 1; }; done
P=0; F=0; ok(){ P=$((P+1)); echo "  PASS  $*"; }; bad(){ F=$((F+1)); echo "  FAIL  $*"; }
HOSTIP=10.77.0.1; CIP=10.77.0.2; PXY=""; FWD_PID=""; NSPID=""; VE=""

cleanup() {
  [ -n "$NSPID" ] && kill -9 "$NSPID" 2>/dev/null
  [ -n "$FWD_PID" ] && kill "$FWD_PID" 2>/dev/null
  sleep 2; [ -n "${VE:-}" ] && ip link del "$VE" 2>/dev/null
  [ "$KEEP" = 1 ] || rm -rf "$ROOT"
}
trap cleanup EXIT

if [ ! -x "$ROOT/usr/bin/env" ]; then
  echo "== debootstrap noble -> $ROOT"
  debootstrap --variant=minbase --include=systemd,systemd-sysv,dbus,iproute2,curl,ca-certificates,gnupg,python3,sudo,iputils-ping noble "$ROOT" "$MIRROR" >/tmp/skyline-debootstrap.log 2>&1 || { tail -5 /tmp/skyline-debootstrap.log; exit 1; }
  printf 'deb %s noble main universe\ndeb %s noble-updates main universe\ndeb https://security.ubuntu.com/ubuntu noble-security main universe\n' "$MIRROR" "$MIRROR" >"$ROOT/etc/apt/sources.list"
  echo skylinetest >"$ROOT/etc/hostname"; rm -f "$ROOT/etc/resolv.conf"; printf 'nameserver 1.1.1.1\n' >"$ROOT/etc/resolv.conf"
fi
rm -rf "$ROOT/opt/skyline-relay"; mkdir -p "$ROOT/opt/skyline-relay"
tar -C "$KIT" --exclude=./.git --exclude=./out --exclude=./.scan-extra -cf - . | tar -C "$ROOT/opt/skyline-relay" -xf -

echo "== 启动容器 (systemd, veth)"
systemd-nspawn -D "$ROOT" -b --register=no --keep-unit --timezone=off --network-veth --console=pipe >/tmp/skyline-nspawn.log 2>&1 &
NSPID=$!
for _ in $(seq 1 40); do ip -br link | grep -q "^ve-" && break; sleep 1; done
VE=$(ip -br link | awk '/^ve-/{print $1}' | head -1 | cut -d@ -f1); [ -n "$VE" ] || { echo "veth 没起来"; tail -5 /tmp/skyline-nspawn.log; exit 1; }
ip addr add "$HOSTIP/24" dev "$VE" 2>/dev/null; ip link set "$VE" up
CPID=$(pgrep -P "$NSPID" | head -1); [ -n "$CPID" ] || CPID=$(pgrep -f "systemd.*" -n)
CE() { nsenter -t "$CPID" -a "$@"; }
for _ in $(seq 1 30); do CE systemctl is-system-running 2>/dev/null | grep -qE 'running|degraded' && break; sleep 1; done
CE ip addr add "$CIP/24" dev host0 2>/dev/null; CE ip link set host0 up; CE ip route add default via "$HOSTIP" 2>/dev/null
if [ -n "${SKYLINE_TEST_PROXY:-}" ]; then
  python3 - "$HOSTIP" "$SKYLINE_TEST_PROXY" >/tmp/skyline-fwd.log 2>&1 <<'PY' &
import socket,threading,sys
bind=sys.argv[1]; th,tp=sys.argv[2].rsplit(":",1)
def pipe(a,b):
    try:
        while True:
            d=a.recv(65536)
            if not d: break
            b.sendall(d)
    except OSError: pass
    finally:
        for s in (a,b):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass
l=socket.socket(); l.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); l.bind((bind,int(tp))); l.listen(50)
while True:
    c,_=l.accept(); u=socket.create_connection((th,int(tp)))
    threading.Thread(target=pipe,args=(c,u),daemon=True).start(); threading.Thread(target=pipe,args=(u,c),daemon=True).start()
PY
  FWD_PID=$!; PXY="http://$HOSTIP:${SKYLINE_TEST_PROXY##*:}"
  CE sh -c "echo 'Acquire::https::Proxy \"$PXY\";' >/etc/apt/apt.conf.d/99proxy"
fi
CE apt-get update >/tmp/skyline-apt.log 2>&1 && ok "容器内 apt-get update" || { bad "容器内 apt 不通（见 /tmp/skyline-apt.log）"; exit 1; }

SUBARG="--with-subscription"
D() { CE env https_proxy="$PXY" HTTPS_PROXY="$PXY" REALITY_SKIP_DEST_CHECK="${REALITY_SKIP_DEST_CHECK:-0}" bash -c "cd /opt/skyline-relay && ./deploy-skyline.sh --ws-backup off --server-ip 203.0.113.10 --ssh-port 40022 --skip-cert --fallback-port 24443 --hop-range 25000-29999 $SUBARG $*" ; }
echo "== 阶段1: 首次部署 (--skip-cert --skip-warp)"
D --skip-warp >/tmp/skyline-run1.log 2>&1 && ok "首次部署退出码 0 且内置 verify 全过" || { bad "首次部署失败"; tail -25 /tmp/skyline-run1.log; }
echo "== 阶段2: 重跑（幂等）"
D --skip-warp >/tmp/skyline-run2.log 2>&1 && ok "重跑退出码 0" || bad "重跑失败"
grep -q '本次是否有改动: 否' /tmp/skyline-run2.log && ok "重跑无任何文件改动（幂等）" || bad "重跑仍有改动"
echo "== 阶段3: --close-ssh22"
D --skip-warp --close-ssh22 >/tmp/skyline-run3.log 2>&1 && ok "关 22 退出码 0" || { bad "关 22 失败"; tail -15 /tmp/skyline-run3.log; }
CE ss -Hltn | awk '{print $4}' | grep -q ':22$' && bad "22 仍在监听" || ok "22 已不监听"
CE ss -Hltn | grep -q ':40022 ' && ok "40022 监听" || bad "40022 未监听"
echo "== 阶段4: 订阅端点 (TCP 443, 自签名证书)"
sleep 2
T=$(CE sh -c "grep ^SUB_TOKEN= /root/skyline/secrets | cut -d= -f2")
code() { CE curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1/$1"; }
[ "$(code "$T/openclash.yaml")" = 200 ] && ok "token 路径 openclash.yaml 200" || bad "openclash.yaml 非 200"
[ "$(code "$T/singbox.json")" = 200 ] && ok "singbox.json 200" || bad "singbox.json 非 200"
[ "$(code "$T/hy2.b64")" = 200 ] && ok "hy2.b64 200" || bad "hy2.b64 非 200"
[ "$(code "wrong/openclash.yaml")" = 404 ] && ok "错误 token 404" || bad "错误 token 非 404"
[ "$(code "$T/secrets")" = 404 ] && ok "非白名单文件 404" || bad "非白名单文件非 404"
[ "$(code "")" = 404 ] && ok "根路径 404" || bad "根路径非 404"
CE sh -c "cd /root/skyline && ./gen-clients.sh --out /tmp/cl >/dev/null 2>&1" && ok "gen-clients.sh 在容器内可运行" || bad "gen-clients.sh 失败"
CE cat /tmp/cl/openclash.yaml >/tmp/skyline-test-openclash.yaml 2>/dev/null
echo "== 阶段4b: 新增项落地检查 (sysctl / sshd 加固 / 自动更新 / 访问日志 / 跳跃 / 伪装)"
# 容器里 /proc/sys 对 net.core.* 只读：这里只验证 sysctl 配置文件内容；真值在真机/live 上验证
CE grep -q '^net.core.rmem_max=16777216' /etc/sysctl.d/99-skyline-net.conf && CE grep -q '^net.netfilter.nf_conntrack_max=131072' /etc/sysctl.d/99-skyline-net.conf && ok "sysctl 配置文件内容正确 (rmem_max/conntrack)" || bad "sysctl 配置文件内容不对"
SSHT=$(CE sshd -T 2>&1); grep -q '^allowtcpforwarding no' <<<"$SSHT" && grep -q '^maxauthtries 3' <<<"$SSHT" && ok "sshd 加固已生效(sshd -T)" || { bad "sshd 加固未生效"; echo "$SSHT" | head -3; CE systemctl status ssh ssh.socket --no-pager 2>&1 | head -15; }
CE apt-config dump | grep -q 'Unattended-Upgrade::Automatic-Reboot "false"' && ok "unattended-upgrades: 不自动重启" || bad "unattended-upgrades 配置"
CE apt-config dump | grep -c 'Unattended-Upgrade::Allowed-Origins::' | grep -qE '^[1-4]$' && ok "unattended-upgrades: Allowed-Origins 仅安全源(#clear 生效)" || bad "Allowed-Origins 不止安全源"
CE sh -c 'grep -q "^\"cloudflare-warp\"" /etc/apt/apt.conf.d/52skyline-unattended || grep -q cloudflare-warp /etc/apt/apt.conf.d/52skyline-unattended' && ok "unattended-upgrades: cloudflare-warp 在黑名单" || bad "warp 不在黑名单"
CE systemctl is-enabled --quiet skyline-cert-check.timer && ok "skyline-cert-check.timer 已启用" || bad "skyline-cert-check.timer 未启用"
CE sh -c 'jq -e ".log.level==\"warn\" or .log.level==\"error\"" /usr/local/etc/sing-box/config.json >/dev/null' && ok "访问日志关闭" || bad "访问日志未关闭"
CE sh -c 'nft list table inet skyline_nat | grep -q "redirect to :443"' && ok "nft skyline_nat 跳跃 redirect 已加载" || bad "skyline_nat 未加载"
CE nft list ruleset | grep -E 'dport' | grep -vE '40022|443|24443|25000-29999|22 ' | grep -q 'accept' && bad "nft 有预期之外的放行端口" || ok "nft 放行端口仅限预期"
H3="curl --http3-only -sk -o /dev/null -w %{http_code} --max-time 25 --resolve 203-0-113-10.sslip.io"
c443=$($H3:443:$CIP https://203-0-113-10.sslip.io:443/ 2>/dev/null || true)
[ -n "$c443" ] && [ "$c443" != 000 ] && ok "HY2 masquerade: UDP 443 对 HTTP/3 探测有正常响应 ($c443)" || bad "HY2 masquerade: UDP 443 无 HTTP/3 响应"
chop=$($H3:27000:$CIP https://203-0-113-10.sslip.io:27000/ 2>/dev/null || true)
[ -n "$chop" ] && [ "$chop" != 000 ] && ok "端口跳跃: UDP 27000 → 443 有 HTTP/3 响应 ($chop)" || bad "端口跳跃: UDP 27000 无响应"
CE nft list table inet skyline_nat | grep -qE 'packets [1-9]' && ok "端口跳跃 nft 计数器>0" || bad "端口跳跃 nft 计数器为 0"

echo "== 阶段6: REALITY (TCP 443, 与订阅端点互斥 → 先 --no-subscription) + 端到端"
FAKE="$(mktemp -d)"; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=fakedest.test" -addext "subjectAltName=DNS:fakedest.test" -keyout "$FAKE/k.pem" -out "$FAKE/c.pem" 2>/dev/null
python3 - "$FAKE" "$HOSTIP" >/tmp/skyline-fakedest.log 2>&1 <<'PY' &
import ssl,socket,sys,threading
d,ip=sys.argv[1],sys.argv[2]
ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.minimum_version=ssl.TLSVersion.TLSv1_3; ctx.load_cert_chain(d+"/c.pem",d+"/k.pem"); ctx.set_alpn_protocols(["h2","http/1.1"])
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind((ip,443)); s.listen(50)
def h(c):
    try:
        t=ctx.wrap_socket(c,server_side=True); t.recv(1024); t.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"); t.close()
    except Exception: pass
while True:
    c,_=s.accept(); threading.Thread(target=h,args=(c,),daemon=True).start()
PY
FKPID=$!
CE sh -c 'echo "10.77.0.1 fakedest.test" >> /etc/hosts'
SUBARG="--no-subscription"; REALITY_SKIP_DEST_CHECK=1
D --skip-warp --close-ssh22 --with-reality --reality-dest fakedest.test >/tmp/skyline-run6.log 2>&1 && ok "REALITY 部署退出码 0 且内置 verify 全过" || { bad "REALITY 部署失败"; tail -25 /tmp/skyline-run6.log; }
CE systemctl is-active --quiet skyline-box && ok "skyline-box(sing-box) active" || bad "skyline-box 未启动"
CE systemctl is-active --quiet xray@reality && bad "旧REALITY不应启动" || ok "未接管旧REALITY实例"
CE test -e /usr/local/etc/xray/reality.json && bad "不应存在旧 xray reality.json" || ok "无旧 xray reality.json"
CE test -e /etc/systemd/system/xray@.service && bad "不应存在 xray@.service" || ok "无 xray@.service"
CE sh -c '[ "$(stat -c "%a %U:%G" /usr/local/etc/sing-box/config.json)" = "640 root:xray" ]' && ok "sing-box 主配置权限 640 root:xray" || bad "sing-box 主配置权限"
CE systemctl is-active --quiet skyline-sub && bad "skyline-sub 仍在运行" || ok "skyline-sub 已停用"
CE ss -Hltnp 'sport = :443' | grep -q sing-box && ok "TCP 443 由 sing-box 监听" || bad "TCP 443 未被 sing-box 监听"
CE ss -Hlunp 'sport = :443' | grep -q sing-box && ok "UDP 443 仍由 HY2 监听" || bad "UDP 443 HY2 丢失"
D --skip-warp --close-ssh22 --with-reality --reality-dest fakedest.test >/tmp/skyline-run6b.log 2>&1 && ok "REALITY 重跑退出码 0" || bad "REALITY 重跑失败"
grep -q '本次是否有改动: 否' /tmp/skyline-run6b.log && ok "REALITY 重跑无改动（幂等）" || { bad "REALITY 重跑仍有改动"; grep -n '已改动\|更新\|写入' /tmp/skyline-run6b.log | head; }
# 未授权探测应看到“真实站点”证书（这里是假目标 fakedest.test）
timeout 15 openssl s_client -connect "$CIP:443" -servername fakedest.test </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | grep -q fakedest.test && ok "REALITY 探测者看到目标站证书（回源转发正常）" || bad "REALITY 探测未转发到目标站"
# 端到端：本机 xray 客户端 与 sing-box 客户端 → REALITY(sing-box 服务端) → 容器 → direct → 本机别名 IP 上的 HTTP 服务
# （sing-box 客户端必须测：Xray REALITY 服务端曾拒绝 sing-box 1.14.4 客户端）
RU=$(CE sh -c '. /root/skyline/secrets; echo $REALITY_UUID'); RS=$(CE sh -c '. /root/skyline/secrets; echo $REALITY_SHORT_ID'); RP=$(CE sh -c '. /root/skyline/state.env; echo $REALITY_PUBLIC_KEY')
XB=$(command -v xray || echo /workspace/tools/xray); SBB=$(command -v sing-box || echo /workspace/tools/sing-box)
ip addr add 198.51.100.77/32 dev lo 2>/dev/null
mkdir -p "$FAKE/www"; echo e2e-ok > "$FAKE/www/index.html"; ( cd "$FAKE/www" && python3 -m http.server 18080 --bind 198.51.100.77 >/dev/null 2>&1 ) & HPID=$!
xcfg() { # $1=socks port $2=shortId -> xray 客户端配置
  jq -n --arg u "$RU" --arg s "$2" --arg p "$RP" --arg ip "$CIP" --argjson sp "$1" '{log:{loglevel:"warning"},inbounds:[{listen:"127.0.0.1",port:$sp,protocol:"socks",settings:{udp:false}}],
    outbounds:[{protocol:"vless",settings:{vnext:[{address:$ip,port:443,users:[{id:$u,encryption:"none",flow:"xtls-rprx-vision"}]}]},streamSettings:{network:"tcp",security:"reality",realitySettings:{serverName:"fakedest.test",fingerprint:"chrome",publicKey:$p,shortId:$s}}}]}'; }
scfg() { # $1=socks port $2=shortId -> sing-box 客户端配置
  jq -n --arg u "$RU" --arg s "$2" --arg p "$RP" --arg ip "$CIP" --argjson sp "$1" '{log:{level:"warn"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$sp}],
    outbounds:[{type:"vless",tag:"proxy",server:$ip,server_port:443,uuid:$u,flow:"xtls-rprx-vision",tls:{enabled:true,server_name:"fakedest.test",utls:{enabled:true,fingerprint:"chrome"},reality:{enabled:true,public_key:$p,short_id:$s}}}]}'; }
for kind in xray singbox; do
  if [ "$kind" = xray ]; then BIN=$XB; run=(run -config); gen=xcfg; else BIN=$SBB; run=(run -c); gen=scfg; fi
  if [ ! -x "$BIN" ] && ! command -v "$BIN" >/dev/null; then echo "  SKIP  无 $kind 客户端，跳过 REALITY 端到端"; continue; fi
  sp=$(shuf -i 51000-59000 -n1)
  $gen "$sp" "$RS" > "$FAKE/c-$kind.json"; "$BIN" "${run[@]}" "$FAKE/c-$kind.json" >"$FAKE/c-$kind.log" 2>&1 & CPID=$!
  $gen "$((sp+1))" deadbeefdeadbeef > "$FAKE/bad-$kind.json"; "$BIN" "${run[@]}" "$FAKE/bad-$kind.json" >/dev/null 2>&1 & BPID=$!
  sleep 3
  [ "$(curl -s --max-time 10 --socks5-hostname 127.0.0.1:$sp http://198.51.100.77:18080/)" = e2e-ok ] && ok "REALITY 端到端[$kind 客户端]: 客户端→TCP443→容器→目标 成功" || { bad "REALITY 端到端[$kind 客户端]失败"; tail -5 "$FAKE/c-$kind.log"; }
  [ "$(curl -s --max-time 8 --socks5-hostname 127.0.0.1:$((sp+1)) http://198.51.100.77:18080/)" = e2e-ok ] && bad "[$kind 客户端] 错误 shortId 竟然能通" || ok "REALITY[$kind 客户端]: 错误 shortId 被拒绝"
  kill "$CPID" "$BPID" 2>/dev/null
done
kill "$HPID" 2>/dev/null; ip addr del 198.51.100.77/32 dev lo 2>/dev/null
kill "$FKPID" 2>/dev/null
CE sh -c 'cd /root/skyline && ./gen-clients.sh --out /tmp/cl3 >/dev/null 2>&1 && grep -q "^vless://" /tmp/cl3/hy2.txt && grep -q mport=25000-29999 /tmp/cl3/hy2.txt' && ok "容器内 gen-clients: 含 REALITY + HOP 节点" || bad "容器内 gen-clients 缺附加节点"
echo "== 阶段7: 回滚演练 (还原首个不含 reality-in 的 sing-box 配置备份)"
BK=$(CE sh -c 'for d in /root/skyline/backup/*; do f="$d/rootfs/usr/local/etc/sing-box/config.json"; [ -f "$f" ] || continue; grep -q reality-in "$f" && continue; basename "$d"; break; done')
[ -n "$BK" ] && CE sh -c "/root/skyline/kit/tools/rollback.sh $BK" >/tmp/skyline-rb.log 2>&1 && ok "rollback.sh $BK 退出码 0" || { bad "rollback 失败/找不到不含 reality-in 的备份"; tail -10 /tmp/skyline-rb.log; }
CE sh -c 'grep -q reality-in /usr/local/etc/sing-box/config.json' && bad "回滚后配置仍含 reality-in" || ok "回滚后配置不再含 reality-in"
CE systemctl is-active --quiet skyline-box && ok "回滚后 skyline-box 继续运行（纯 HY2）" || bad "回滚后 skyline-box 未保持 active"
CE sh -c "ss -Hltnp 'sport = :443' | grep -q sing-box" && bad "回滚后 TCP 443 仍被 sing-box 监听" || ok "回滚后 TCP 443 不再被 sing-box 监听"
CE systemctl is-active --quiet xray@reality && bad "回滚后 xray@reality 竟在运行" || ok "回滚后 xray@reality 未运行"
if [ "$WARP" = 1 ]; then
  echo "== 阶段5: WARP 安装试跑（预期在注册处失败）"
  D --close-ssh22 >/tmp/skyline-run5.log 2>&1; CE dpkg-query -W cloudflare-warp 2>/dev/null | grep -q "2026" && ok "钉死版本的 cloudflare-warp deb 通过指纹+sha256 校验并安装" || bad "WARP deb 未装上"
  grep -q 'WARP 注册失败' /tmp/skyline-run5.log && echo "  INFO  WARP 注册失败（容器无法连 Cloudflare MASQUE，预期）"
fi
echo "== 结果: PASS=$P FAIL=$F  (日志: /tmp/skyline-run*.log)"
[ "$F" -eq 0 ]
