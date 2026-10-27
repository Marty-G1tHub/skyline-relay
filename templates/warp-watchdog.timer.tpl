[Unit]
Description=Run WARP watchdog every 2 minutes
[Timer]
OnBootSec=90
OnUnitActiveSec=2min
AccuracySec=15s
[Install]
WantedBy=timers.target
