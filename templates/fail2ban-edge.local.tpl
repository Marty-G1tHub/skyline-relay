[DEFAULT]
banaction = nftables-multiport
banaction_allports = nftables-allports
backend = systemd
bantime.increment = false
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
port = @@SSH_PORTS_CSV@@
backend = systemd
mode = aggressive
maxretry = 4
findtime = 10m
bantime = 1h

[recidive]
enabled = true
backend = systemd
logpath = /var/log/fail2ban.log
banaction = nftables-allports
protocol = all
maxretry = 3
findtime = 1d
bantime = 1w
