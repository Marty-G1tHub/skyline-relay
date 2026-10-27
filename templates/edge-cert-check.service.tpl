[Unit]
Description=skyline-relay: certificate expiry / renewal-failure check

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/edge-cert-check.sh
