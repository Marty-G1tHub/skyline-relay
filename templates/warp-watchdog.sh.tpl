#!/usr/bin/env bash
set -u
exec 9>/run/warp-watchdog.lock
flock -n 9 || exit 0

PROXY_PORT="@@WARP_SOCKS_PORT@@"
CHECK_V6="@@WARP_CHECK_V6@@"
PROXY="socks5h://127.0.0.1:${PROXY_PORT}"
TRACE_URL="https://www.cloudflare.com/cdn-cgi/trace"
MAX_TIME=10

chk_v4() {
  local out
  out=$(curl --noproxy "" --proxy "$PROXY" --silent --show-error --fail --max-time "$MAX_TIME" "$TRACE_URL" 2>/dev/null) || return 1
  grep -q '^warp=on$' <<<"$out"
}

chk_v6() {
  local v6 out
  v6=$(getent ahostsv6 www.cloudflare.com 2>/dev/null | awk '$1 ~ /:/ && $1 !~ /^::ffff:/ {print $1; exit}') || true
  if [ -z "$v6" ]; then
    logger -t warp-watchdog "WARP IPv6 probe skipped: local DNS returned no AAAA for www.cloudflare.com"
    return 2
  fi
  out=$(curl --noproxy "" --socks5 "127.0.0.1:${PROXY_PORT}" --resolve "www.cloudflare.com:443:[${v6}]" --silent --show-error --fail --max-time "$MAX_TIME" "$TRACE_URL" 2>/dev/null) || return 1
  grep -q '^warp=on$' <<<"$out" && grep -q '^ip=.*:' <<<"$out" && ! grep -qi '^ip=::ffff:' <<<"$out"
}

chk_all() {
  chk_v4 || return 1
  if [ "$CHECK_V6" = "1" ]; then
    local rc=0
    chk_v6 || rc=$?
    if [ "$rc" -eq 1 ]; then
      return 1
    fi
  fi
  return 0
}

if chk_all; then
  exit 0
fi
sleep 3
if chk_all; then
  logger -t warp-watchdog "WARP transient probe failure recovered on retry; no action taken"
  exit 0
fi

logger -t warp-watchdog "WARP probe failed twice consecutively; attempting reconnect"
if ! systemctl is-active --quiet warp-svc; then
  systemctl start warp-svc >/dev/null 2>&1 || true
  sleep 3
fi
timeout 15 warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
sleep 2
timeout 15 warp-cli --accept-tos connect >/dev/null 2>&1 || true
sleep 5
if chk_all; then
  logger -t warp-watchdog "WARP recovered after reconnect"
  exit 0
fi

logger -t warp-watchdog "WARP reconnect failed; escalating to systemctl restart warp-svc"
systemctl restart warp-svc >/dev/null 2>&1 || true
sleep 4
timeout 15 warp-cli --accept-tos connect >/dev/null 2>&1 || true
sleep 6
if chk_all; then
  logger -t warp-watchdog "WARP recovered after warp-svc restart"
else
  logger -t warp-watchdog "WARP recovery FAILED after warp-svc restart"
fi
