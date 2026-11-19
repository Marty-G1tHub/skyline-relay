[Unit]
Description=skyline-relay订阅端点（HTTPS TCP443与私密令牌路径）
After=network.target

[Service]
User=xray
Group=xray
EnvironmentFile=/root/skyline/sub.env
ExecStart=/usr/bin/python3 /usr/local/lib/skyline-sub/server.py --root @@SUB_ROOT@@ --cert /etc/xray/certs/@@DOMAIN@@/fullchain.pem --key /etc/xray/certs/@@DOMAIN@@/key.pem --port 443
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6
Restart=on-failure

[Install]
WantedBy=multi-user.target
