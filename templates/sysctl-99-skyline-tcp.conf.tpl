# skyline-relay 可选 TCP_TUNE=1（--tcp-tune）。关闭：tools/apply-stream-tune.sh --disable 或 deploy-skyline.sh --no-tcp-tune（删文件并恢复启用前的值）
# TCP 长连接稳定性（行情/WebSocket 这类长时间挂着、时忙时闲的流；改动只需 sysctl -p，不需重启任何服务）
#   空闲后不重新慢启动（行情突发时不被压回小窗口）
net.ipv4.tcp_slow_start_after_idle=0
#   PMTU 黑洞时自动探测降 MSS（隧道/办公网中间盒丢 ICMP 时防止大包卡死）
net.ipv4.tcp_mtu_probing=1
#   开了 SO_KEEPALIVE 但没自设参数的套接字：5 分钟空闲开始探测，30s 间隔，5 次失败判死（默认 2 小时太久）
net.ipv4.tcp_keepalive_time=300
net.ipv4.tcp_keepalive_intvl=30
net.ipv4.tcp_keepalive_probes=5
#   未发送队列上限：减少 bbr+fq 下应用层排队延迟，对吞吐影响很小
net.ipv4.tcp_notsent_lowat=131072
#   TCP 自动调优上限 16MB（例：300Mbps × 170ms RTT 的 BDP≈6.4MB，内核默认 4/6MB 上限偏小）
net.ipv4.tcp_rmem=4096 131072 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
