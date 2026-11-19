[Unit]
Description=skyline-relay证书到期与续期故障检查

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/skyline-cert-check.sh
