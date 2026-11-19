[Unit]
Description=WARP本机代理出口看门狗
After=warp-svc.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/warp-watchdog.sh
