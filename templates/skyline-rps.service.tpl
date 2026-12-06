[Unit]
Description=skyline-relay 网卡多核 RPS 软中断收包调优 (RPS_TUNE=1)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/skyline-rps.sh apply
ExecStop=/usr/local/sbin/skyline-rps.sh reset

[Install]
WantedBy=multi-user.target
