#!/usr/bin/env python3
"""本机隔离认证：TLS终止端→真实WS后端→SOCKS客户端。
仅在测试配置中插入精确放行假站点的规则，不放宽生产私网保护。
不创建公网隧道、账号、systemd服务或主机防火墙规则。
"""
import http.server
import json
import os
from pathlib import Path
import shutil
import socket
import socketserver
import ssl
import subprocess
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Target(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"skyline-ws-auth-ok")

    def log_message(self, *_args):
        pass


def main():
    for tool in ("sing-box", "curl", "openssl"):
        if not shutil.which(tool):
            raise SystemExit(f"缺少必要测试工具： {tool}")
    children = []
    servers = []
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        clean = {"PATH": os.environ.get("PATH", ""), "HOME": os.environ.get("HOME", "/tmp"),
                 "LANG": os.environ.get("LANG", "C.UTF-8"), "SKYLINE_DIR": str(t / "primary")}
        # 标准输出只有合成测试配置，保存在源码目录之外。
        config = json.loads(subprocess.check_output(
            ["bash", "-c", '. lib/common.sh; . lib/ws.sh; SERVER_IP=203.0.113.10; '
             'HY2_PASSWORD=TESTPASSWORD; WS_BACKUP_MODE=off; IPV4_ONLY_DIRECT=on; resolve_params; '
             'WS_UUID=$(cat /proc/sys/kernel/random/uuid); '
             'WS_PATH=/auth-test; WS_PORT=18080; ws_server'], cwd=ROOT, env=clean))
        ws_port = free_port()
        config["inbounds"][0]["listen_port"] = ws_port
        config["log"] = {"level": "debug", "timestamp": True}
        test_uuid = config["inbounds"][0]["users"][0]["uuid"]
        # 私网拒绝之前放行本机回环目标，仅用于本测试，不会进入生产配置。
        rules = config.setdefault("route", {}).setdefault("rules", [])
        insert_at = 1 if rules and rules[0].get("action") == "sniff" else 0
        rules.insert(insert_at, {"ip_cidr": ["127.0.0.1/32"], "outbound": "direct"})
        (t / "server.json").write_text(json.dumps(config))
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(t / "key.pem"), "-out", str(t / "cert.pem"),
                        "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(t / "cert.pem", t / "key.pem")

        class Relay(socketserver.BaseRequestHandler):
            def handle(self):
                try:
                    with context.wrap_socket(self.request, server_side=True) as tls:
                        with socket.create_connection(("127.0.0.1", ws_port), timeout=3) as backend:
                            def upload():
                                try:
                                    while True:
                                        data = tls.recv(65536)
                                        if not data:
                                            break
                                        backend.sendall(data)
                                except OSError:
                                    pass
                                finally:
                                    try:
                                        backend.shutdown(socket.SHUT_WR)
                                    except OSError:
                                        pass
                            threading.Thread(target=upload, daemon=True).start()
                            while True:
                                data = backend.recv(65536)
                                if not data:
                                    return
                                tls.sendall(data)
                except (OSError, ssl.SSLError):
                    pass

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        try:
            target = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Target)
            # 回环目标已在路由层放行；此处不再改生产出站。
            (t / "server.json").write_text(json.dumps(config))
            relay = Server(("127.0.0.1", 0), Relay)
            servers.extend([target, relay])
            for server in servers:
                threading.Thread(target=server.serve_forever, daemon=True).start()
            log = (t / "server.log").open("w")
            backend = subprocess.Popen(["sing-box", "run", "-c", str(t / "server.json")], stdout=log, stderr=log)
            children.append(backend)
            time.sleep(0.5)
            assert backend.poll() is None, "后端提前退出"

            def request(identity, hostname="localhost"):
                port = free_port()
                cfg = {"log": {"level": "debug"},
                       "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": port}],
                       "outbounds": [{"type": "vless", "server": "127.0.0.1", "server_port": relay.server_address[1],
                                      "uuid": identity, "tls": {"enabled": True, "server_name": hostname,
                                                               "certificate_path": str(t / "cert.pem")},
                                      "transport": {"type": "ws", "path": "/auth-test", "headers": {"Host": "localhost"}}}]}
                (t / "client.json").write_text(json.dumps(cfg))
                with (t / "client.log").open("w") as client_log:
                    process = subprocess.Popen(["sing-box", "run", "-c", str(t / "client.json")], stdout=client_log, stderr=client_log)
                    children.append(process)
                    try:
                        time.sleep(0.4)
                        assert process.poll() is None, "客户端提前退出"
                        return subprocess.run(["curl", "--noproxy", "", "--silent", "--show-error", "--fail", "--max-time", "4",
                                               "--proxy", f"socks5h://127.0.0.1:{port}",
                                               f"http://127.0.0.1:{target.server_address[1]}/"], capture_output=True)
                    finally:
                        process.terminate()
                        process.wait(timeout=5)

            good = request(test_uuid)
            if good.returncode != 0:
                print("curl诊断：", good.returncode, good.stderr.decode(), good.stdout)
                print("客户端：", (t / "client.log").read_text())
                print("服务端：", (t / "server.log").read_text())
            assert good.returncode == 0 and good.stdout == b"skyline-ws-auth-ok", "正确TLS/WS/VLESS请求失败"
            assert request(str(uuid.uuid4())).returncode != 0, "错误UUID未被拒绝"
            assert request(test_uuid, "invalid.example.com").returncode != 0, "错误TLS主机名未被拒绝"
            print("通过：真实回环TLS/WS/VLESS认证、错误UUID拒绝、TLS主机名验证")
        finally:
            for process in children:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)
            for server in servers:
                server.shutdown()
                server.server_close()


if __name__ == "__main__":
    main()
