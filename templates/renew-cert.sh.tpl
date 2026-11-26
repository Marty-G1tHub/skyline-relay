#!/bin/bash
# Cert renewal: acme.sh tls-alpn-01 standalone on TCP 443.
# TCP 443 可能被 skyline-box 的 REALITY 入站或 skyline-sub（订阅）占用：只有“acme.sh 即将真正续期”(到了 Le_NextRenewTime，
# 或证书剩余 <= 33 天)时才临时停掉占用 TCP 443 的单元，结束后无论成败都拉起。HY2 只听 UDP 443，无 REALITY 时不必停主进程。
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
  # 仅当主进程占用 TCP 443（REALITY）时才停 skyline-box；否则只停订阅端点。
  if ss -Hltnp 'sport = :443' 2>/dev/null | grep -q sing-box; then
    if systemctl is-active --quiet skyline-box 2>/dev/null; then systemctl stop skyline-box; STOPPED="$STOPPED skyline-box"; fi
  fi
  if systemctl is-active --quiet skyline-sub 2>/dev/null; then systemctl stop skyline-sub; STOPPED="$STOPPED skyline-sub"; fi
  for _ in 1 2 3 4 5 6 7 8 9 10; do ss -Hltn 'sport = :443' | grep -q . || break; sleep 1; done
fi
/root/.acme.sh/acme.sh --cron --home /root/.acme.sh
rc=$?
echo "$(date -u +%FT%TZ) acme_cron_rc=$rc renewal_attempted=$due" > "$STATUS"
exit $rc
