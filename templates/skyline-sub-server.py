#!/usr/bin/env python3
"""skyline-relay 订阅端点：只在 TCP 443 上用现有 Let's Encrypt 证书，按「随机 token 路径」提供几个静态文件。

  GET /<token>/openclash.yaml   -> OpenClash / Mihomo 配置（普通版）
  GET /<token>/openclash-rithmic.yaml -> 电脑行情优化版（仅 RITHMIC_PIN=1 时存在，否则 404）
  GET /<token>/singbox.json     -> NetProxy (sing-box) 节点订阅 {"outbounds":[...]}
  GET /<token>/hy2.txt          -> hysteria2:// 分享链接（明文）
  GET /<token>/hy2.b64          -> 同上 base64（v2rayN 风格订阅）

其它任何路径 / 方法 / token 错误：一律 404 空响应；不记录访问日志（避免 token 落盘）。
token 由环境变量 SKYLINE_SUB_TOKEN 提供（systemd EnvironmentFile，root 600）。
"""
import argparse, hmac, os, re, ssl, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ALLOWED = {
    "openclash.yaml": "text/yaml; charset=utf-8",
    "openclash-rithmic.yaml": "text/yaml; charset=utf-8",
    "singbox.json": "application/json; charset=utf-8",
    "hy2.txt": "text/plain; charset=utf-8",
    "hy2.b64": "text/plain; charset=utf-8",
}
TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{22,128}$")


def make_handler(root, token):
    token_b = token.encode()

    class H(BaseHTTPRequestHandler):
        server_version = "nginx"
        sys_version = ""
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):  # 不记录
            pass

        def _nf(self):
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "close")
            self.end_headers()

        def _serve(self, head):
            path = self.path.split("?", 1)[0]
            parts = path.split("/")
            if len(parts) != 3 or parts[0] != "":
                return self._nf()
            tok, name = parts[1], parts[2]
            if not hmac.compare_digest(tok.encode(), token_b) or name not in ALLOWED:
                return self._nf()
            fp = os.path.join(root, name)
            try:
                with open(fp, "rb") as f:
                    data = f.read()
            except OSError:
                return self._nf()
            self.send_response(200)
            self.send_header("Content-Type", ALLOWED[name])
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            if not head:
                self.wfile.write(data)

        def do_GET(self):
            self._serve(False)

        def do_HEAD(self):
            self._serve(True)

        def _other(self):
            self._nf()

        do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = _other

    return H


class TLSThreadingHTTPServer(ThreadingHTTPServer):
    """监听明文 TCP，把 TLS 握手放到工作线程并加上超时，避免单个慢连接堵住 accept。"""

    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64

    def __init__(self, server_address, request_handler_class, ssl_ctx):
        self.ssl_ctx = ssl_ctx
        super().__init__(server_address, request_handler_class)

    def finish_request(self, request, client_address):
        tls_sock = None
        try:
            request.settimeout(10)
            tls_sock = self.ssl_ctx.wrap_socket(request, server_side=True)
            tls_sock.settimeout(10)
            super().finish_request(tls_sock, client_address)
        except (ssl.SSLError, OSError, TimeoutError):
            pass
        finally:
            for sock in (tls_sock, request):
                if sock is None:
                    continue
                try:
                    sock.close()
                except OSError:
                    pass

    def handle_error(self, request, client_address):
        return


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True, help="存放四个文件的目录")
    ap.add_argument("--cert", required=True)
    ap.add_argument("--key", required=True)
    ap.add_argument("--port", type=int, default=443)
    ap.add_argument("--bind", default="0.0.0.0")
    a = ap.parse_args()
    token = os.environ.get("SKYLINE_SUB_TOKEN", "")
    if not TOKEN_RE.match(token):
        sys.exit("SKYLINE_SUB_TOKEN 缺失或太短（至少 22 个 URL-safe 字符）")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(a.cert, a.key)
    srv = TLSThreadingHTTPServer((a.bind, a.port), make_handler(a.root, token), ctx)
    srv.serve_forever()


if __name__ == "__main__":
    main()
