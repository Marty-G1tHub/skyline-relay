[Unit]
Description=Xray HY2+Salamander standby (skyline-relay; SALAMANDER_PORT=@@SALAMANDER_PORT@@)
Documentation=https://xtls.github.io/
After=network.target nss-lookup.target

[Service]
User=xray
Group=xray
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=yes
UMask=0077
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/salamander.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000
OOMScoreAdjust=-500
RuntimeDirectory=xray-salamander
RuntimeDirectoryMode=0755

[Install]
WantedBy=multi-user.target
