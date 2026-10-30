[Unit]
Description=skyline-relay: nightly route monitor (nexttrace + ping)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/edge-route-monitor.sh
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=30min
