[Unit]
Description=skyline-relay: daily certificate expiry check

[Timer]
OnCalendar=*-*-* 06:17:00
RandomizedDelaySec=1800
Persistent=true

[Install]
WantedBy=timers.target
