[Unit]
Description=skyline-relay定时路由检查（nexttrace与ping）
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/skyline-route-monitor.sh
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=30min
