[Unit]
Description=skyline-relay independent VLESS WebSocket backup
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
