#!/usr/sbin/nft -f
# skyline-relay: default-deny host firewall (replaces ufw)
# Only table "inet skyline" is managed here; fail2ban keeps its own table (inet f2b-table).
table inet skyline
delete table inet skyline
table inet skyline_nat
delete table inet skyline_nat

table inet skyline {
  chain input {
    type filter hook input priority filter; policy drop;
    ct state invalid drop
    ct state established,related accept
    iif "lo" accept
    ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded, parameter-problem } limit rate 20/second burst 50 packets accept
    meta l4proto ipv6-icmp limit rate 50/second burst 100 packets accept
@@NFT_SSH_RULES@@
    tcp dport 443 accept comment "tls-alpn-01 / https"
    udp dport @@HY2_PORT@@ accept comment "hysteria2"
@@NFT_FALLBACK_RULE@@
@@NFT_EXTRA_RULES@@
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
  chain output {
    type filter hook output priority filter; policy accept;
  }
}
@@NFT_HOP_BLOCK@@
