[Unit]
Description=skyline-relay 单进程服务（sing-box：HY2 主力，按需含 VLESS+WS 与 REALITY）
Documentation=https://sing-box.sagernet.org/
After=network-online.target nss-lookup.target warp-svc.service
Wants=network-online.target

[Service]
User=xray
Group=xray
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
UMask=0077
ProtectSystem=strict
ReadWritePaths=-/var/log/skyline
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
ExecStart=/usr/local/bin/sing-box run -c /usr/local/etc/sing-box/config.json
ExecStartPre=/usr/local/bin/sing-box check -c /usr/local/etc/sing-box/config.json
Restart=on-failure
RestartSec=3
LimitNPROC=10000
LimitNOFILE=1000000
OOMScoreAdjust=-500
RuntimeDirectory=skyline-box
RuntimeDirectoryMode=0755

[Install]
WantedBy=multi-user.target
