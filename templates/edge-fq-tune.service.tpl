[Unit]
Description=skyline-relay: fq flow_limit tuning (FQ_FLOW_LIMIT=@@FQ_FLOW_LIMIT@@)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/edge-fq-tune.sh apply
ExecStop=/usr/local/sbin/edge-fq-tune.sh reset

[Install]
WantedBy=multi-user.target
