#!/usr/bin/env python3
"""根据环境变量与 config/ 域名清单渲染 sing-box 1.14.4 服务端配置（stdout）。

只使用 1.14 现行字段：dns.servers 用 {"type":"local","tag":"local"}；
嗅探用路由 action: sniff，禁止入站 sniff / override_destination / domain_strategy。
不读取、不输出真实主机凭据以外的调用方已注入占位值；本文件不含任何个人标识。
"""
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlparse

EXITS = ("direct", "warp-v6", "warp", "landing")
QUIC_MODES = ("global", "google", "off")
IPV4_MODES = ("auto", "on", "off")


def die(msg: str) -> None:
    print(f"[FATAL] {msg}", file=sys.stderr)
    raise SystemExit(1)


def env(name: str, default: str = "") -> str:
    return os.environ.get(name, default)


def kit_dir() -> Path:
    return Path(os.environ.get("KIT_DIR") or Path(__file__).resolve().parent.parent)


def load_lines(path: Path) -> list[str]:
    if not path.is_file():
        die(f"缺少域名清单: {path}")
    out: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if line:
            out.append(line)
    return out


def load_v2fly(path: Path) -> tuple[list[str], list[str]]:
    suffixes: list[str] = []
    exact: list[str] = []
    for line in load_lines(path):
        if line.startswith("full:"):
            host = line[5:].strip()
            if host:
                exact.append(host)
        else:
            suffixes.append(line)
    if not suffixes and not exact:
        die(f"清单为空: {path}")
    return suffixes, exact


def port_int(name: str, default: int | None = None) -> int:
    raw = env(name, "" if default is None else str(default))
    if not re.fullmatch(r"[0-9]+", raw or ""):
        die(f"{name} 非法: {raw}")
    val = int(raw)
    if not 1 <= val <= 65535:
        die(f"{name} 超出端口范围: {val}")
    return val


def parse_landing(raw: str) -> dict[str, Any]:
    text = raw.strip()
    if not text:
        die("CLEAN_LANDING 为空")
    if "://" not in text:
        text = "socks5://" + text
    u = urlparse(text)
    if u.scheme not in ("socks5", "socks"):
        die("CLEAN_LANDING 仅支持 socks5://host:port 或 host:port")
    host = unquote(u.hostname or "")
    if not host:
        die("CLEAN_LANDING 缺少主机")
    port = u.port
    if port is None:
        die("CLEAN_LANDING 缺少端口")
    out: dict[str, Any] = {
        "type": "socks",
        "tag": "landing",
        "server": host,
        "server_port": int(port),
        "version": "5",
    }
    if u.username:
        out["username"] = unquote(u.username)
    if u.password is not None and u.password != "":
        out["password"] = unquote(u.password)
    return out


def need_landing(exits: list[str]) -> bool:
    return "landing" in exits


def reject_rule(**extra: Any) -> dict[str, Any]:
    rule: dict[str, Any] = {"action": "reject", "method": "default", "no_drop": True}
    rule.update(extra)
    return rule


def domain_rule(suffixes: list[str], exact: list[str] | None = None, **extra: Any) -> dict[str, Any]:
    rule: dict[str, Any] = {}
    if suffixes:
        rule["domain_suffix"] = list(suffixes)
    if exact:
        rule["domain"] = list(exact)
    if not suffixes and not exact:
        die("域名规则缺少匹配条件")
    rule.update(extra)
    return rule


def resolve_exit(name: str, raw: str, google_exit: str) -> str:
    value = (raw or "direct").strip()
    if name == "translate" and value == "inherit":
        return google_exit
    if value not in EXITS:
        die(f"--{name}-exit 非法: {raw}（允许 {', '.join(EXITS)}"
            + ("|inherit" if name == "translate" else "") + "）")
    return value


def socks_outbound(tag: str, host: str, port: int, user: str = "", password: str = "") -> dict[str, Any]:
    out: dict[str, Any] = {
        "type": "socks",
        "tag": tag,
        "server": host,
        "server_port": port,
        "version": "5",
    }
    if user:
        out["username"] = user
    if password:
        out["password"] = password
    return out


def hy2_inbound(tag: str, listen_port: int, password: str, cert: Path, key: Path,
                server_name: str, masq: Any, ignore_bw: bool, up: int, down: int,
                stream_tune: bool, obfs_password: str = "") -> dict[str, Any]:
    inbound: dict[str, Any] = {
        "type": "hysteria2",
        "tag": tag,
        "listen": "::",
        "listen_port": listen_port,
        "users": [{"name": "personal", "password": password}],
        "tls": {
            "enabled": True,
            "server_name": server_name,
            "alpn": ["h3"],
            "certificate_path": str(cert),
            "key_path": str(key),
        },
    }
    if masq is not None:
        inbound["masquerade"] = masq
    if ignore_bw:
        inbound["ignore_client_bandwidth"] = True
    else:
        inbound["up_mbps"] = up
        inbound["down_mbps"] = down
    if obfs_password:
        inbound["obfs"] = {"type": "salamander", "password": obfs_password}
    if stream_tune:
        inbound["tcp_keep_alive"] = "60s"
        inbound["tcp_keep_alive_interval"] = "15s"
    return inbound


def build_masq() -> Any:
    mode = env("MASQ_MODE", "proxy")
    if mode == "none":
        return None
    if mode == "proxy":
        return {
            "type": "proxy",
            "url": env("MASQ_URL", "https://www.wikipedia.org"),
            "rewrite_host": True,
        }
    if mode == "string":
        return {
            "type": "string",
            "content": (
                "<html><head><title>404 Not Found</title></head>"
                "<body><center><h1>404 Not Found</h1></center>"
                "<hr><center>nginx</center></body></html>"
            ),
            "headers": {"Content-Type": "text/html"},
            "status_code": 404,
        }
    die(f"MASQ_MODE 非法: {mode}（proxy|string|none）")
    return None


def emit_proxy_exit(rules: list[dict[str, Any]], suffixes: list[str], exact: list[str],
                    dest: str, *, prefer_v6: bool, quic_global: bool) -> None:
    """把某组域名送到 warp / warp-v6 / landing。WARP/落地 SOCKS 不支持可靠 UDP，故拒绝 UDP。"""
    if prefer_v6:
        rules.append(domain_rule(suffixes, exact, action="resolve", server="local", strategy="prefer_ipv6"))
    if not quic_global:
        rules.append(domain_rule(suffixes, exact, network="udp", **reject_rule()))
    else:
        # 全局已拦 UDP 443；仍拒绝该组全部 UDP，避免其它端口误进 SOCKS。
        rules.append(domain_rule(suffixes, exact, network="udp", **reject_rule()))
    rules.append(domain_rule(suffixes, exact, network="tcp", outbound=dest))


def emit_direct_ahead(rules: list[dict[str, Any]], suffixes: list[str], exact: list[str] | None,
                      ipv4_only: bool, cidrs: list[str] | None = None) -> None:
    """必须排在代理出站之前的直出组：无 IPv6 时先拒 IPv6 再 direct。"""
    if ipv4_only:
        if suffixes or exact:
            rules.append(domain_rule(suffixes, exact or [], ip_version=6, **reject_rule()))
        if cidrs:
            rules.append({"ip_cidr": list(cidrs), "ip_version": 6, **reject_rule()})
    if suffixes or exact:
        rules.append(domain_rule(suffixes, exact or [], outbound="direct"))
    if cidrs:
        rules.append({"ip_cidr": list(cidrs), "outbound": "direct"})


def build() -> dict[str, Any]:
    kit = kit_dir()
    cfg = kit / "config"
    google_exit = resolve_exit("google", env("GOOGLE_EXIT", "direct"), "direct")
    gemini_exit = resolve_exit("gemini", env("GEMINI_EXIT", "direct"), google_exit)
    translate_raw = env("TRANSLATE_EXIT", "inherit") or "inherit"
    translate_exit = resolve_exit("translate", translate_raw, google_exit)
    quic = env("QUIC_REJECT", "global") or "global"
    if quic not in QUIC_MODES:
        die(f"--quic-reject 非法: {quic}（global|google|off）")
    ipv4_mode = env("IPV4_ONLY_DIRECT", "auto") or "auto"
    if ipv4_mode not in IPV4_MODES:
        die(f"--ipv4-only-direct 非法: {ipv4_mode}（auto|on|off）")
    ipv4_only = env("IPV4_ONLY_EFFECTIVE", "")
    if ipv4_only not in ("on", "off"):
        die("IPV4_ONLY_EFFECTIVE 必须由调用方解析为 on 或 off")
    ipv4_only_on = ipv4_only == "on"

    exits = [gemini_exit, google_exit, translate_exit]
    landing_raw = env("CLEAN_LANDING", "").strip()
    if need_landing(exits) and not landing_raw:
        die("已选择 *-exit=landing，但未提供 --clean-landing；拒绝生成（不会静默回落）")
    if landing_raw and not need_landing(exits):
        # 允许预先配置落地出站，即使当前出口尚未切到 landing。
        pass

    hy2_password = env("HY2_PASSWORD")
    if not hy2_password:
        die("缺少 HY2_PASSWORD")
    hy2_port = port_int("HY2_PORT", 443)
    domain = env("DOMAIN")
    if not domain:
        die("缺少 DOMAIN")
    cert_dir = Path(env("CERT_DIR") or f"/etc/xray/certs/{domain}")
    cert = cert_dir / "fullchain.pem"
    key = cert_dir / "key.pem"
    warp_port = port_int("WARP_SOCKS_PORT", 40000)
    access_on = env("ACCESS_LOG", "off") == "on"
    stream_tune = env("STREAM_TUNE", "0") == "1"
    up = int(env("UP_MBPS", "0") or "0")
    down = int(env("DOWN_MBPS", "0") or "0")
    ignore_bw = up <= 0 and down <= 0
    masq = build_masq()

    claude = load_lines(cfg / "claude-domains.txt")
    openai = load_lines(cfg / "openai-domains.txt")
    grok = load_lines(cfg / "grok-domains.txt")
    translate = load_lines(cfg / "translate-domains.txt")
    google = load_lines(cfg / "google-domains.txt")
    gem_s, gem_d = load_v2fly(cfg / "google-deepmind.txt")
    rithmic_dom = load_lines(cfg / "direct-pin-domains.txt")
    rithmic_cidr = load_lines(cfg / "direct-pin-cidrs.txt")
    static_dom = load_lines(cfg / "static-socks-domains.txt")

    inbound_mode = env("SINGBOX_INBOUNDS", "all") or "all"
    inbounds: list[dict[str, Any]] = []
    if inbound_mode in ("all", "hy2"):
        inbounds.append(hy2_inbound(
            "hy2-in", hy2_port, hy2_password, cert, key, domain, masq,
            ignore_bw, up, down, stream_tune,
        ))
        fb = env("FALLBACK_PORT", "").strip()
        if fb:
            inbounds.append(hy2_inbound(
                "hy2-fallback", port_int("FALLBACK_PORT"), hy2_password, cert, key, domain, masq,
                ignore_bw, up, down, stream_tune,
            ))
        sal_port = env("SALAMANDER_PORT", "").strip()
        sal_pw = env("SALAMANDER_PASSWORD", "").strip()
        if sal_port:
            if not sal_pw:
                die("SALAMANDER_PORT 已设但缺少 SALAMANDER_PASSWORD")
            inbounds.append(hy2_inbound(
                "hy2-salamander", int(sal_port), hy2_password, cert, key, domain, masq,
                ignore_bw, up, down, stream_tune, obfs_password=sal_pw,
            ))
    if inbound_mode in ("all", "ws"):
        ws_mode = env("WS_BACKUP_MODE", "off") or "off"
        want_ws = inbound_mode == "ws" or ws_mode in ("quick", "domain")
        if want_ws:
            ws_uuid = env("WS_UUID")
            ws_path = env("WS_PATH")
            if not ws_uuid or not ws_path:
                die("启用 VLESS+WS 备用需要 WS_UUID 与 WS_PATH")
            ws_port = port_int("WS_PORT", 18080)
            ws_in: dict[str, Any] = {
                "type": "vless",
                "tag": "ws-backup",
                "listen": "127.0.0.1",
                "listen_port": ws_port,
                "users": [{"uuid": ws_uuid}],
                "transport": {"type": "ws", "path": ws_path},
            }
            if stream_tune:
                ws_in["tcp_keep_alive"] = "60s"
                ws_in["tcp_keep_alive_interval"] = "15s"
            inbounds.append(ws_in)
    if inbound_mode in ("all", "reality") and env("REALITY_ENABLE", "0") == "1":
        for key_name in ("REALITY_UUID", "REALITY_PRIVATE_KEY", "REALITY_SHORT_ID", "REALITY_DEST"):
            if not env(key_name):
                die(f"启用 REALITY 需要 {key_name}")
        reality: dict[str, Any] = {
            "type": "vless",
            "tag": "reality-in",
            "listen": "::",
            "listen_port": port_int("REALITY_PORT", 443),
            "users": [{"uuid": env("REALITY_UUID"), "flow": "xtls-rprx-vision"}],
            "tls": {
                "enabled": True,
                "server_name": env("REALITY_DEST"),
                "reality": {
                    "enabled": True,
                    "handshake": {"server": env("REALITY_DEST"), "server_port": 443},
                    "private_key": env("REALITY_PRIVATE_KEY"),
                    "short_id": [env("REALITY_SHORT_ID")],
                },
            },
        }
        if stream_tune:
            reality["tcp_keep_alive"] = "60s"
            reality["tcp_keep_alive_interval"] = "15s"
        inbounds.append(reality)
    if not inbounds:
        die("没有可渲染的入站（检查 SINGBOX_INBOUNDS / 协议开关）")

    direct: dict[str, Any] = {"type": "direct", "tag": "direct"}
    if ipv4_only_on:
        direct["domain_resolver"] = {"server": "local", "strategy": "ipv4_only"}
    if stream_tune:
        direct["tcp_keep_alive"] = "30s"
        direct["tcp_keep_alive_interval"] = "15s"

    outbounds: list[dict[str, Any]] = [
        direct,
        socks_outbound("warp", "127.0.0.1", warp_port),
        socks_outbound("warp-v6", "127.0.0.1", warp_port),
    ]
    static_host = env("STATIC_SOCKS_HOST", "").strip()
    if static_host:
        outbounds.append(socks_outbound(
            "static-socks",
            static_host,
            port_int("STATIC_SOCKS_PORT"),
            env("STATIC_SOCKS_USER"),
            env("STATIC_SOCKS_PASS"),
        ))
    if landing_raw:
        outbounds.append(parse_landing(landing_raw))

    rules: list[dict[str, Any]] = [
        {"action": "sniff", "timeout": "300ms"},
        reject_rule(ip_is_private=True),
    ]
    google_family = list(dict.fromkeys(google + gem_s + translate))
    google_exact = list(gem_d)
    if quic == "global":
        rules.append(reject_rule(network="udp", port=443))
    elif quic == "google":
        rules.append(domain_rule(google_family, google_exact, network="udp", port=443, **reject_rule()))

    # Rithmic / ATAS：永远原生直出，且必须排在任何 WARP/落地之前。
    emit_direct_ahead(rules, rithmic_dom, None, ipv4_only_on, cidrs=rithmic_cidr)

    # 固定 SOCKS（历史开关，通常覆盖 Claude）排在默认 Claude→WARP 之前。
    if static_host:
        rules.append(domain_rule(static_dom, None, outbound="static-socks"))

    # Claude → warp（若已被 static-socks 覆盖，本规则不会命中那些后缀）。
    emit_proxy_exit(rules, claude, [], "warp", prefer_v6=False, quic_global=(quic == "global"))

    # 可选 AI IP 兜底：与 Claude 一样走 warp，fail-closed。
    if env("AI_IP_RULES", "0") == "1":
        ip_file = Path(env("AI_IPS_FILE") or Path(env("SKYLINE_DIR", "/root/skyline")) / "ai-ips.txt")
        if not ip_file.is_file() or not load_lines(ip_file):
            die(f"AI_IP_RULES=1 但 {ip_file} 不存在或为空；先运行 tools/gen-ai-ips.sh")
        ips = load_lines(ip_file)
        rules.append({"ip_cidr": ips, "network": "udp", **reject_rule()})
        rules.append({"ip_cidr": ips, "network": "tcp", "outbound": "warp"})

    def emit_google_like(suffixes: list[str], exact: list[str], dest: str, *, force_ahead_direct: bool) -> None:
        if dest == "direct":
            if force_ahead_direct:
                emit_direct_ahead(rules, suffixes, exact, ipv4_only_on)
            # 否则放到全局 IPv6 拒绝之后，由最终 direct 接手（若仍需显式规则，调用方再补）。
            return
        tag = dest
        emit_proxy_exit(rules, suffixes, exact, tag, prefer_v6=(dest == "warp-v6"), quic_global=(quic == "global"))

    # Gemini 必须在通用 Google 之前。
    gemini_ahead = gemini_exit == "direct" and google_exit != "direct"
    emit_google_like(gem_s, gem_d, gemini_exit, force_ahead_direct=gemini_ahead)

    # 翻译：inherit 时不单独发规则（跟随 Google）。独立 direct 且 Google 不是 direct 时必须提前。
    translate_inherit = translate_raw == "inherit"
    if not translate_inherit:
        trans_ahead = translate_exit == "direct" and google_exit != "direct"
        # 即使 google 也是 direct，独立 direct 在无 IPv6 时仍要在全局规则前显式拒 IPv6？
        # 若 google 也是 direct，全局 IPv6 拒绝即可，不必单独发。
        if translate_exit == "direct" and google_exit == "direct":
            pass
        else:
            emit_google_like(translate, [], translate_exit, force_ahead_direct=trans_ahead)

    emit_google_like(google, [], google_exit, force_ahead_direct=False)

    # 有 IPv6 能力的代理出站之后、其余原生 direct 之前。
    if ipv4_only_on:
        rules.append(reject_rule(ip_version=6))

    # ChatGPT / Grok 显式直出（在 IPv6 拒绝之后）。
    rules.append(domain_rule(openai, None, outbound="direct"))
    rules.append(domain_rule(grok, None, outbound="direct"))
    # 当 Gemini/Google/翻译最终为 direct 且没有提前发规则时，在此补显式直出，便于验收与对照。
    if gemini_exit == "direct" and not gemini_ahead:
        rules.append(domain_rule(gem_s, gem_d, outbound="direct"))
    if (not translate_inherit) and translate_exit == "direct" and google_exit == "direct":
        rules.append(domain_rule(translate, None, outbound="direct"))
    if google_exit == "direct":
        rules.append(domain_rule(google, None, outbound="direct"))

    dns: dict[str, Any] = {"servers": [{"type": "local", "tag": "local"}]}
    route: dict[str, Any] = {"final": "direct", "rules": rules}
    if ipv4_only_on:
        dns["strategy"] = "ipv4_only"
        route["default_domain_resolver"] = {"server": "local", "strategy": "ipv4_only"}
    else:
        route["default_domain_resolver"] = {"server": "local"}

    log: dict[str, Any] = {"level": "info" if access_on else "warn", "timestamp": True}
    if access_on:
        log["output"] = "/var/log/skyline/box.log"

    return {
        "log": log,
        "dns": dns,
        "inbounds": inbounds,
        "outbounds": outbounds,
        "route": route,
    }


def main() -> None:
    cfg = build()
    json.dump(cfg, sys.stdout, ensure_ascii=False, indent=2)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
