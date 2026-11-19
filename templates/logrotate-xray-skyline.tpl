/var/log/xray/*.log {
    weekly
    rotate 4
    size 20M
    compress
    missingok
    notifempty
    copytruncate
}
