#!/usr/bin/env python3
"""Local-only TLS terminator -> real WS backend -> SOCKS client authentication test.
An isolated direct route to the dummy local HTTP target is inserted only in this test.
No public tunnel, account, systemd service or host firewall is created.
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
    for tool in ("xray", "sing-box", "curl", "openssl"):
        if not shutil.which(tool):
            raise SystemExit(f"required test tool missing: {tool}")
    children = []
    servers = []
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        env = dict(os.environ, EDGE_DIR=str(t / "primary"))
        # stdout contains only synthetic test configuration, kept outside checkout.
        config = json.loads(subprocess.check_output(
            ["bash", "-c", '. lib/common.sh; . lib/ws.sh; SERVER_IP=203.0.113.10; '
             'HY2_PASSWORD=TESTPASSWORD; resolve_params; WS_UUID=$(cat /proc/sys/kernel/random/uuid); '
             'WS_PATH=/auth-test; WS_PORT=18080; ws_server'], cwd=ROOT, env=env))
        ws_port = free_port()
        config["inbounds"][0]["port"] = ws_port
        config["log"]["loglevel"] = "debug"
        test_uuid = config["inbounds"][0]["settings"]["clients"][0]["id"]
        config["routing"]["rules"].insert(0, {"type": "field", "ip": ["127.0.0.1/32"], "outboundTag": "direct"})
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
            # Xray final outbound independently protects private addresses. Limit the
            # fixture-only exception to the one dummy target port, never production.
            for outbound in config["outbounds"]:
                if outbound["tag"] == "direct":
                    outbound["settings"]["finalRules"] = [{"action": "allow", "network": "tcp", "ip": ["127.0.0.1/32"], "port": target.server_port}]
            (t / "server.json").write_text(json.dumps(config))
            relay = Server(("127.0.0.1", 0), Relay)
            servers.extend([target, relay])
            for server in servers:
                threading.Thread(target=server.serve_forever, daemon=True).start()
            log = (t / "server.log").open("w")
            backend = subprocess.Popen(["xray", "run", "-config", str(t / "server.json")], stdout=log, stderr=log)
            children.append(backend)
            time.sleep(0.5)
            assert backend.poll() is None, "backend exited"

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
                        assert process.poll() is None, "client exited"
                        return subprocess.run(["curl", "--noproxy", "", "--silent", "--show-error", "--fail", "--max-time", "4",
                                               "--proxy", f"socks5h://127.0.0.1:{port}",
                                               f"http://127.0.0.1:{target.server_address[1]}/"], capture_output=True)
                    finally:
                        process.terminate()
                        process.wait(timeout=5)

            good = request(test_uuid)
            if good.returncode != 0:
                print("curl:", good.returncode, good.stderr.decode(), good.stdout)
                print("client:", (t / "client.log").read_text())
                print("server:", (t / "server.log").read_text())
            assert good.returncode == 0 and good.stdout == b"skyline-ws-auth-ok", "valid TLS/WS/VLESS request failed"
            assert request(str(uuid.uuid4())).returncode != 0, "bad UUID accepted"
            assert request(test_uuid, "invalid.example.com").returncode != 0, "wrong TLS hostname accepted"
            print("PASS: real local TLS/WS/VLESS authentication, wrong UUID rejected, TLS hostname verified")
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
