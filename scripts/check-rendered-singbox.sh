#!/usr/bin/env bash
# 把渲染出的服务端配置中的证书路径换成临时自签，然后 sing-box check，拒绝 deprecated。
set -euo pipefail
cfg=${1:?}
command -v sing-box >/dev/null || { echo "sing-box 未安装" >&2; exit 2; }
td=$(mktemp -d)
trap 'rm -rf "$td"' EXIT
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=check" \
  -keyout "$td/key.pem" -out "$td/fullchain.pem" 2>/dev/null
python3 - "$cfg" "$td/c.json" "$td/fullchain.pem" "$td/key.pem" <<'PY'
import json,sys
src,dst,cert,key=sys.argv[1:]
cfg=json.load(open(src))
for inn in cfg.get("inbounds") or []:
    tls=inn.get("tls") or {}
    if "certificate_path" in tls:
        tls["certificate_path"]=cert
    if "key_path" in tls:
        tls["key_path"]=key
    if tls:
        inn["tls"]=tls
json.dump(cfg, open(dst,"w"))
PY
msg=$(sing-box check -c "$td/c.json" 2>&1) || { printf '%s\n' "$msg" >&2; exit 1; }
if grep -qi deprecated <<<"$msg"; then printf '%s\n' "$msg" >&2; exit 1; fi
exit 0
