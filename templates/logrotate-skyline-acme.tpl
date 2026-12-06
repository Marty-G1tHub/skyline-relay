/var/log/acme-renew.log {
    weekly
    rotate 4
    size 5M
    compress
    missingok
    notifempty
    copytruncate
}
