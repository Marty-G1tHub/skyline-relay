[Unit]
Description=skyline-relay TEMP test tunnel (no uptime guarantee)
After=network-online.target skyline-ws.service
[Service]
DynamicUser=true
ExecStart=/usr/local/lib/skyline-relay/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:@@WS_PORT@@
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
Restart=no
