[Unit]
Description=skyline-relay: nightly route monitor timer

[Timer]
OnCalendar=@@MONITOR_CALENDAR@@
AccuracySec=1min
Persistent=false

[Install]
WantedBy=timers.target
