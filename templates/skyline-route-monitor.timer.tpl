[Unit]
Description=skyline-relay: nightly route monitor timer

[Timer]
OnCalendar=@@MONITOR_CALENDAR@@
AccuracySec=1min
@@MONITOR_RANDOM_DELAY_LINE@@
Persistent=false

[Install]
WantedBy=timers.target
