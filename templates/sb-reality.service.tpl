[Unit]
Description=sing-box REALITY inbound (TCP, see REALITY_PORT)
After=network-online.target warp-svc.service
Wants=network-online.target

[Service]
User=xray
Group=xray
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
UMask=0077
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box-reality/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1000000
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
