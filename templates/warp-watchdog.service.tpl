[Unit]
Description=WARP local proxy egress watchdog
After=warp-svc.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/warp-watchdog.sh
