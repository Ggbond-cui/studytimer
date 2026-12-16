#!/usr/bin/env python3
# st-panel.py — StudyTimer 可观测性桥（随用随起，Ctrl+C 即关）
# 把 mihomo 的 unix 控制socket + 本地面板静态文件伺服在同一个回环端口上，
# 仅绑 127.0.0.1，不落任何常驻进程；退出即消失，不改变最小暴露面。
# 用法: python3 st-panel.py [port]   （默认 37221）
import http.client
import http.server
import os
import socket
import socketserver
import sys
import threading

PANEL_DIR = os.path.expanduser("~/.local/share/st-panel/panel")
CTL_SOCK = os.path.expanduser("~/Library/Application Support/StudyTimer/.ctl.sock")
BIND = "127.0.0.1"
DEFAULT_PORT = 37221

# 需要转发给内核的 API 前缀（其余一律当静态文件伺服）
API_PREFIXES = (
    "/connections", "/logs", "/traffic", "/memory", "/version",
    "/configs", "/rules", "/proxies", "/providers", "/dns",
    "/restart", "/upgrade", "/group",
)


class UnixHTTPConnection(http.client.HTTPConnection):
    """走 unix socket 的 http.client 连接"""

    def __init__(self, sock_path):
        super().__init__("localhost")
        self._sock_path = sock_path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(self._sock_path)
        self.sock = s


def pump(a, b):
    """双向字节泵：a/b 两个 socket 互拷，任一侧断开则两侧都关"""
    try:
        while True:
            data = a.recv(65536)
            if not data:
                break
            b.sendall(data)
    except OSError:
        pass
    finally:
        try:
            b.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        try:
            a.close()
            b.close()
        except OSError:
            pass


class Handler(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def __init__(self, *a, **kw):
        super().__init__(*a, directory=PANEL_DIR, **kw)

    # ---------- WebSocket 升级：原始转发 + 双向泵 ----------
    def _is_ws(self):
        return (self.headers.get("Upgrade", "").lower() == "websocket"
                and "upgrade" in self.headers.get("Connection", "").lower())

    def _forward_ws(self):
        # 原样重造请求行与头，发给 unix socket
        req = "%s %s %s\r\n" % (self.command, self.path, self.request_version)
        hdrs = []
        for k, v in self.headers.items():
            if k.lower() in ("host",):
                continue  # Host 由 mihomo 侧无感，替换为 localhost
            hdrs.append("%s: %s\r\n" % (k, v))
        hdrs.append("Host: localhost\r\n")
        try:
            us = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            us.connect(CTL_SOCK)
            us.sendall((req + "".join(hdrs) + "\r\n").encode("latin-1"))
        except OSError as e:
            self.send_error(502, "control socket unavailable: %s" % e)
            return

        # 读内核响应头（逐字节直到 \r\n\r\n，避免吃掉 WS 首帧）
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = us.recv(4096)
            if not chunk:
                self.send_error(502, "control socket closed during handshake")
                return
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        status_line = head.split(b"\r\n")[0]
        self.connection.sendall(head + b"\r\n\r\n")
        if b" 101 " not in status_line:
            # 非 101（如 404）：把剩余 body 一起回给客户端后结束
            self.connection.sendall(rest)
            us.close()
            self.close_connection = True
            return
        # 101：剩余首帧先回放，然后双向泵直到任一侧关闭
        if rest:
            self.connection.sendall(rest)
        t = threading.Thread(target=pump, args=(self.connection, us), daemon=True)
        t.start()
        pump(us, self.connection)  # 本线程负责另一方向
        self.close_connection = True

    # ---------- 普通 API：http.client 转发 ----------
    def _forward_api(self):
        body = None
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            body = self.rfile.read(n)
        conn = UnixHTTPConnection(CTL_SOCK)
        try:
            conn.putrequest(self.command, self.path, skip_host=True,
                            skip_accept_encoding=True)
            for k, v in self.headers.items():
                if k.lower() in ("host", "connection", "accept-encoding"):
                    continue
                conn.putheader(k, v)
            conn.putheader("Host", "localhost")
            conn.putheader("Connection", "close")
            if body:
                conn.putheader("Content-Length", str(len(body)))
            conn.endheaders()
            if body:
                conn.send(body)
            resp = conn.getresponse()
            data = resp.read()
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() in ("transfer-encoding", "connection",
                                 "content-length"):
                    continue
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError as e:
            self.send_error(502, "control socket unavailable: %s" % e)
        finally:
            conn.close()

    def _route(self):
        if self._is_ws():
            self._forward_ws()
            return
        if any(self.path.startswith(p) for p in API_PREFIXES):
            self._forward_api()
            return
        # 其余按静态文件伺服（/ 即面板首页）
        super().do_GET()

    do_GET = _route
    do_PUT = _route
    do_POST = _route
    do_PATCH = _route
    do_DELETE = _route

    def log_message(self, fmt, *args):
        sys.stderr.write("[st-panel] %s\n" % (fmt % args))


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_PORT
    if not os.path.exists(CTL_SOCK):
        sys.exit("控制 socket 不存在（StudyTimer 没在跑？）: %s" % CTL_SOCK)
    if not os.path.exists(os.path.join(PANEL_DIR, "index.html")):
        sys.exit("面板资产缺失: %s" % PANEL_DIR)
    srv = Server((BIND, port), Handler)
    print("st-panel: http://%s:%d/  （Ctrl+C 退出，退出后不留任何进程/端口）"
          % (BIND, port))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
