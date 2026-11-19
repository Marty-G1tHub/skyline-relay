#!/bin/bash
# skyline-relay: 证书续期失败告警。证书剩余 < @@CERT_ALERT_DAYS@@ 天 → journald 记 err 级别(syslog 优先级 3) 并写状态文件；
# 另外把 acme.sh 最近一次 cron 退出码(由 renew-cert.sh 记录)带出来。可用 `journalctl -t skyline-cert-check` 或 `systemctl status skyline-cert-check` 查看。
DOMAIN=@@DOMAIN@@
DAYS=@@CERT_ALERT_DAYS@@
CERT=/etc/xray/certs/$DOMAIN/fullchain.pem
ST=/var/lib/skyline/cert-check.status
mkdir -p /var/lib/skyline
now=$(date -u +%FT%TZ)
if [ ! -s "$CERT" ]; then
  echo "$now FAIL cert-missing $CERT" > "$ST"; logger -t skyline-cert-check -p user.err "FAIL: 证书缺失 $CERT"; exit 2
fi
end=$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)
left=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
renew=""; [ -r /var/lib/skyline/cert-renew.status ] && renew=$(cat /var/lib/skyline/cert-renew.status)
if [ -e "/etc/xray/certs/$DOMAIN/SELF_SIGNED" ]; then
  echo "$now WARN self-signed days_left=$left" > "$ST"; logger -t skyline-cert-check -p user.warning "自签名证书(--skip-cert 部署), 剩余 ${left} 天"; exit 0
fi
if ! openssl x509 -in "$CERT" -noout -checkend $((DAYS*86400)) >/dev/null 2>&1; then
  echo "$now FAIL days_left=$left renew='$renew'" > "$ST"
  logger -t skyline-cert-check -p user.err "FAIL: 证书剩余 ${left} 天(<${DAYS})，自动续期很可能已失败。最近续期记录: ${renew:-无}。排查: /root/.acme.sh/acme.sh --cron --home /root/.acme.sh --debug"
  exit 1
fi
echo "$now OK days_left=$left renew='$renew'" > "$ST"
logger -t skyline-cert-check -p user.info "OK: 证书剩余 ${left} 天; 最近续期记录: ${renew:-无}"
exit 0
