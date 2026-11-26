[Unit]
Description=skyline-relay独立VLESS与WebSocket备用（sing-box 回环后端）
After=network-online.target
[Service]
User=xray
Group=xray
ExecStart=/usr/local/bin/sing-box run -c /etc/skyline-ws/config.json
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
Restart=no
