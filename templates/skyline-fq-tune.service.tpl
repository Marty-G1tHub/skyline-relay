[Unit]
Description=skyline-relay的fq队列参数调整 (FQ_FLOW_LIMIT=@@FQ_FLOW_LIMIT@@)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/skyline-fq-tune.sh apply
ExecStop=/usr/local/sbin/skyline-fq-tune.sh reset

[Install]
WantedBy=multi-user.target
