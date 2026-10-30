# OpenClash / Mihomo (Clash Meta) 配置 —— skyline-relay 生成
@@CLASH_HEADER_NOTE@@
# 节点: Hysteria2 -> @@SERVER_IP@@:@@HY2_PORT@@ (证书: Let's Encrypt, 域名 @@DOMAIN@@)
# 服务端负责 AI 分流 (OpenAI/Gemini/Claude -> WARP)，客户端只需: 国内直连 / 其余走代理。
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
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "+.@@SNI_DIRECT_RULE@@"
    - "time.*.com"
    - "ntp.*.com"
    - "+.msftconnecttest.com"
    - "+.msftncsi.com"
    - "localhost.ptlogin2.qq.com"
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  nameserver:
    - https://dns.alidns.com/dns-query
    - https://doh.pub/dns-query
  proxy-server-nameserver:
    - https://dns.alidns.com/dns-query
  nameserver-policy:
    "geosite:cn": [https://dns.alidns.com/dns-query, https://doh.pub/dns-query]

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

rules:
  # 客户端侧 QUIC 兜底: AI 域名的 UDP(QUIC) 直接拒绝，让浏览器回落 TCP（服务端同样有此规则）
  - @@AI_CLASH_RULE@@
  # VPS 自身 / 证书域名直连，避免回环
  - IP-CIDR,@@SERVER_IP@@/32,DIRECT,no-resolve
  - DOMAIN-SUFFIX,@@SNI_DIRECT_RULE@@,DIRECT
@@CLASH_RITHMIC_RULES@@
  # 私网 / 本地
  - GEOIP,LAN,DIRECT,no-resolve
  - DOMAIN-SUFFIX,local,DIRECT
  # 国内直连
  - GEOSITE,CN,DIRECT
  - GEOIP,CN,DIRECT,no-resolve
  # 其余走代理 (AI 域名由服务端自动走 WARP)
  - MATCH,PROXY
