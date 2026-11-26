#!/bin/sh
chgrp xray /etc/xray/certs/@@DOMAIN@@/key.pem
chmod 640 /etc/xray/certs/@@DOMAIN@@/key.pem
chmod 755 /etc/xray /etc/xray/certs /etc/xray/certs/@@DOMAIN@@
systemctl reload-or-restart skyline-box 2>/dev/null || true
