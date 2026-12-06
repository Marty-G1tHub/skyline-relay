# OpenClash / Mihomo (Clash Meta) 配置 —— skyline-relay 生成
@@CLASH_HEADER_NOTE@@
# 节点: Hysteria2 -> @@SERVER_IP@@:@@HY2_PORT@@ (证书: Let's Encrypt, 域名 @@DOMAIN@@)
# 服务端负责按策略分流（默认 Claude -> WARP，Google/Gemini 按服务端出口参数直出或走 WARP），客户端只需: 禁 QUIC / 国内直连 / 其余走代理。
# 本文件遵循定版 Mihomo YAML 模板与红线（Windows FlClash TUN / OpenWrt OpenClash Meta）。
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: false
unified-delay: true
tcp-concurrent: true
find-process-mode: off
external-controller: 127.0.0.1:9090

dns:
  enable: true
  listen: 0.0.0.0:1053
  ipv6: false
  use-hosts: true
  use-system-hosts: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "+.lan"
    - "+.local"
    - "+.sslip.io"
@@CLASH_FAKEIP_EXTRA@@
    - "time.*.com"
    - "ntp.*.com"
    - "+.pool.ntp.org"
    - "+.msftncsi.com"
    - "localhost.ptlogin2.qq.com"
  nameserver:
    - https://223.5.5.5/dns-query
    - https://223.6.6.6/dns-query
  proxy-server-nameserver:
    - https://223.5.5.5/dns-query
    - https://223.6.6.6/dns-query

hosts:
  "dns.msftncsi.com": 131.107.255.255

tun:
  auto-route: true
  auto-detect-interface: true
  strict-route: true
  stack: mixed
  dns-hijack:
    - any:53
    - tcp://any:53

sniffer:
  enable: false
  force-dns-mapping: true
  parse-pure-ip: false
  override-destination: true
  sniff:
    HTTP:
      ports: [80, 8080-8880]
      override-destination: true
    TLS:
      ports: [443, 8443]
  skip-domain: []

proxies:
  - name: @@NODE_NAME@@
    type: hysteria2
    server: @@SERVER_IP@@        # 直接用 IP，避免依赖 DNS；SNI 用有效证书域名
    port: @@HY2_PORT@@
    password: "@@HY2_PASSWORD@@"
    sni: @@DOMAIN@@
    alpn:
      - h3
    skip-cert-verify: false
    @@CLASH_OBFS@@
    @@CLASH_OBFS_PW@@
    @@CLASH_UP@@
    @@CLASH_DOWN@@
@@CLASH_EXTRA_PROXIES@@

proxy-groups:
  - name: PROXY
    type: select
    proxies:
@@CLASH_AUTO_NAME_LINE@@
      - @@NODE_NAME@@
@@CLASH_EXTRA_NAMES@@
      - DIRECT
@@CLASH_AUTO_GROUP@@
@@CLASH_RITHMIC_GROUP@@

rules:
  # 1. 节点防回环直连（必须排在禁 QUIC 之前，避免误杀 UDP 443 的 HY2 出站）
@@CLASH_LOOP_RULES@@
  # 2. 禁用 QUIC（逼迫浏览器与应用回落 TCP）
  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT
@@CLASH_RITHMIC_RULES@@
  # 4. 明确境外专有规则
  - GEOSITE,google,PROXY
  # 5. 私网与国内直连（顺序固定）
  - GEOSITE,private,DIRECT
  - GEOIP,private,DIRECT,no-resolve
  - GEOSITE,cn,DIRECT
  - GEOIP,CN,DIRECT,no-resolve
  # 6. 兜底
  - MATCH,PROXY
