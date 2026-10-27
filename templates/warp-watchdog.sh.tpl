#!/usr/bin/env bash
set -u
TEST_URL="https://api4.ipify.org"; MAX_TIME=8
chk(){ curl --proxy socks5h://127.0.0.1:40000 --silent --fail --max-time "$MAX_TIME" "$TEST_URL" >/dev/null 2>&1; }
if ! chk; then
  logger -t warp-watchdog "WARP proxy check failed; reconnecting"
  systemctl is-active --quiet warp-svc || systemctl start warp-svc
  sleep 3
  warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
  sleep 2
  warp-cli --accept-tos connect >/dev/null 2>&1 || true
  sleep 5
  if chk; then logger -t warp-watchdog "WARP recovered"; else logger -t warp-watchdog "WARP recovery FAILED"; fi
fi
