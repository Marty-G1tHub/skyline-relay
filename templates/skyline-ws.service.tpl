[Unit]
Description=skyline-relay独立VLESS与WebSocket备用
After=network-online.target
[Service]
User=xray
Group=xray
ExecStart=/usr/local/bin/xray run -config /etc/skyline-ws/config.json
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
Restart=no
