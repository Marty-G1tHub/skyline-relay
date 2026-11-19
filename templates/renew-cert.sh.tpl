#!/bin/bash
# Cert renewal: acme.sh tls-alpn-01 standalone on TCP 443.
# TCP 443 同时可能被 sb-reality（REALITY） / skyline-sub(订阅) 占用：只有“acme.sh 即将真正续期”(到了 Le_NextRenewTime，
# 或证书剩余 <= 33 天)时才临时停掉它们，结束后无论成败都拉起（skyline-sub 借此加载新证书）。平时 cron 空跑不会打断任何连接。
# 结果写入 /var/lib/skyline/cert-renew.status，供 skyline-cert-check 读取并告警。
DOMAIN=@@DOMAIN@@
CERT=/etc/xray/certs/$DOMAIN/fullchain.pem
STATUS=/var/lib/skyline/cert-renew.status
mkdir -p /var/lib/skyline
STOPPED=""
restore() { for u in $STOPPED; do systemctl start "$u"; done; }
trap restore EXIT
due=0
conf=$(ls /root/.acme.sh/"${DOMAIN}"_ecc/"${DOMAIN}".conf /root/.acme.sh/"${DOMAIN}"/"${DOMAIN}".conf 2>/dev/null | head -1)
nrt=""; [ -n "$conf" ] && nrt=$(sed -n "s/^Le_NextRenewTime='\\?\([0-9]*\)'\\?.*/\1/p" "$conf" | head -1)
if [ -n "$nrt" ]; then [ "$(date +%s)" -ge "$nrt" ] && due=1
else openssl x509 -in "$CERT" -noout -checkend $((33*86400)) >/dev/null 2>&1 || due=1; fi
if [ "$due" = 1 ]; then
  for u in sb-reality skyline-sub; do
    if systemctl is-active --quiet "$u" 2>/dev/null; then systemctl stop "$u"; STOPPED="$STOPPED $u"; fi
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do ss -Hltn 'sport = :443' | grep -q . || break; sleep 1; done
fi
/root/.acme.sh/acme.sh --cron --home /root/.acme.sh
rc=$?
echo "$(date -u +%FT%TZ) acme_cron_rc=$rc renewal_attempted=$due" > "$STATUS"
exit $rc
