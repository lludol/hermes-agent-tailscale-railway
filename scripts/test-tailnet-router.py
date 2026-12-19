#!/usr/bin/env python3
"""Fast checks for `tailnet serve` (hermes/tailnet.py), no Docker needed.

    python3 scripts/test-tailnet-router.py [path/to/tailnet.py]

KEEP_GOING=1 reports every failed check instead of stopping at the first.

Starts the router as a subprocess against a fake SOCKS5 proxy (standing in for
the tailscale service) and a local HTTP server (standing in for the public
internet), then checks which way each connection goes: names under
TAILNET_DOMAIN and Tailscale IPs through the proxy, everything else (including
other tailnets' *.ts.net names) directly. Standard library only.
"""
import contextlib
import http.server
import importlib.util
import io
import json
import os
import resource
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TAILNET_PY = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "hermes", "tailnet.py")
SECRET = "Bearer do-not-log-me-0123456789"

DOMAIN = "example.ts.net"  # TAILNET_DOMAIN of the main router

# Runs the real CLI (`main(["serve", ...])`) with the proxy config, the proxy
# port, the router port and the handshake timeout pointed at this test.
BOOTSTRAP = """
import importlib.util, sys
spec = importlib.util.spec_from_file_location("tailnet", sys.argv[1])
tailnet = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tailnet)
tailnet.CONFIG, tailnet.SOCKS_PORT, tailnet.ROUTER_PORT = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
tailnet.HANDSHAKE_TIMEOUT = float(sys.argv[6])
try:
    sys.exit(tailnet.main(["serve", "--ready-fd", sys.argv[5]]))
except tailnet.TailnetError as error:
    tailnet.warn(error)
    sys.exit(1)
"""

checks = 0
failed = 0
KEEP_GOING = os.environ.get("KEEP_GOING") == "1"


def check(condition, message):
    global checks, failed
    if not condition:
        print(f"  FAIL {message}", file=sys.stderr, flush=True)
        failed += 1
        if not KEEP_GOING:
            sys.exit(1)
        return
    checks += 1
    print(f"  ok   {message}")


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def read_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise ConnectionError("closed")
        data += chunk
    return data


def read_all(sock):
    data = b""
    while chunk := sock.recv(65536):
        data += chunk
    return data


# ---- fake tailscale service: SOCKS5 proxy ------------------------------------
class FakeSocks:
    """Records each CONNECT target. Port 443 targets echo bytes back; others
    answer one HTTP request with a JSON description of what they received."""

    def __init__(self):
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        self.targets = []
        self.deny = set()
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try:
                client, _ = self.listener.accept()
            except OSError:  # closed by the test
                return
            threading.Thread(target=self.handle, args=(client,), daemon=True).start()

    def handle(self, sock):
        with sock:
            try:
                count = read_exact(sock, 2)[1]
                read_exact(sock, count)
                sock.sendall(b"\x05\x00")
                _, _, _, kind = read_exact(sock, 4)
                if kind == 1:
                    host = socket.inet_ntop(socket.AF_INET, read_exact(sock, 4))
                elif kind == 4:
                    host = socket.inet_ntop(socket.AF_INET6, read_exact(sock, 16))
                else:
                    host = read_exact(sock, read_exact(sock, 1)[0]).decode()
                port = int.from_bytes(read_exact(sock, 2), "big")
                self.targets.append((kind, host, port))
                if host in self.deny:
                    sock.sendall(b"\x05\x02\x00\x01\x00\x00\x00\x00\x00\x00")  # not allowed by rules
                    return
                sock.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
                if host.startswith("eof."):  # answers only after the client's EOF (half-close)
                    sock.sendall(b"got:%d" % len(read_all(sock)))
                    return
                if host.startswith("rst."):  # dies with a reset once the tunnel carries data
                    sock.recv(1)
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, b"\x01\x00\x00\x00\x00\x00\x00\x00")
                    return
                if port == 443:
                    while data := sock.recv(65536):
                        sock.sendall(data)
                    return
                head = b""
                while b"\r\n\r\n" not in head:
                    chunk = sock.recv(65536)
                    if not chunk:
                        return
                    head += chunk
                lines = head.split(b"\r\n\r\n", 1)[0].decode("latin-1").split("\r\n")
                body = json.dumps({"via": "tailnet", "target": [host, port], "request": lines[0],
                                   "headers": lines[1:]}).encode()
                sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
                             % (len(body), body))
            except (OSError, ConnectionError):
                pass


# ---- fake public internet: a direct HTTP server ------------------------------
class Direct(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"via": "direct", "path": self.path}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


WORKDIR = tempfile.mkdtemp(prefix="tailnet-router-test-")
ROUTERS = []


def start_router(socks_port, config_text, handshake=30, preexec_fn=None):
    """Start `tailnet serve` with its own config; returns (process, port, ready pipe, stderr path)."""
    index = len(ROUTERS)
    config = os.path.join(WORKDIR, f"config-{index}")
    with open(config, "w") as handle:
        handle.write(config_text)
    port = free_port()
    ready_r, ready_w = os.pipe()
    stderr_path = os.path.join(WORKDIR, f"stderr-{index}")
    with open(stderr_path, "w") as stderr:
        router = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", BOOTSTRAP, TAILNET_PY, config, str(socks_port), str(port),
             str(ready_w), str(handshake)],
            pass_fds=(ready_w,), stderr=stderr, preexec_fn=preexec_fn,
        )
    os.close(ready_w)
    ROUTERS.append(router)
    return router, port, ready_r, stderr_path


def load_module():
    """tailnet.py imported in this process, for checks of single functions."""
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("tailnet_under_test", TAILNET_PY)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def unit_checks():
    print("==> routing rule (is_tailnet)")
    tailnet = load_module()
    config = os.path.join(WORKDIR, "unit-config")
    tailnet.CONFIG = config
    with open(config, "w") as handle:
        handle.write(f"proxy-host\ndomain={DOMAIN.upper()}.\n")
    check(tailnet.read_config() == ("proxy-host", DOMAIN), "config: line 1 proxy host, then domain=... (normalized)")
    check(tailnet.is_tailnet(f"peer.{DOMAIN}") and tailnet.is_tailnet(f"Peer.{DOMAIN}.") and tailnet.is_tailnet(DOMAIN),
          "TAILNET_DOMAIN set: names under it (and itself) are tailnet")
    check(not tailnet.is_tailnet("node.other-tailnet.ts.net") and not tailnet.is_tailnet(f"x{DOMAIN}")
          and not tailnet.is_tailnet(f"{DOMAIN}.evil.com"), "TAILNET_DOMAIN set: other *.ts.net names are not")
    check(tailnet.is_tailnet("100.64.0.1") and tailnet.is_tailnet("[fd7a:115c:a1e0::1]")
          and tailnet.is_tailnet("::ffff:100.101.102.103"), "Tailscale IPs are tailnet (v4, v6, v4-mapped)")
    check(not tailnet.is_tailnet("100.100.100.100") and not tailnet.is_tailnet("fd7a:115c:a1e0::53")
          and not tailnet.is_tailnet("100.128.0.1") and not tailnet.is_tailnet("8.8.8.8"),
          "100.100.100.100, fd7a:115c:a1e0::53 and other IPs are not")
    with open(config, "w") as handle:
        handle.write("proxy-host\n")  # TAILNET_DOMAIN unset (also the old one-line format)
    stderr = io.StringIO()
    with contextlib.redirect_stderr(stderr):
        legacy = tailnet.is_tailnet("node.any.ts.net") and tailnet.is_tailnet("other.ts.net")
    check(legacy and stderr.getvalue().count("TAILNET_DOMAIN is not set") == 1,
          "unset, `tailnet` command: any *.ts.net name (as before), with a one-time hint")
    tailnet.ANY_TS_NET_WITHOUT_DOMAIN = False
    check(not tailnet.is_tailnet("node.any.ts.net") and tailnet.is_tailnet("100.64.0.1"),
          "unset, router for Hermes (`serve`): Tailscale IPs only")
    with socket.create_server(("127.0.0.1", 0)) as listener, \
            socket.create_connection(listener.getsockname()) as sock:
        getattr(tailnet, "keepalive", lambda _: None)(sock)
        options = [sock.getsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE)] + [
            sock.getsockopt(socket.IPPROTO_TCP, option)
            for option in (socket.TCP_KEEPIDLE, socket.TCP_KEEPINTVL, socket.TCP_KEEPCNT)]
    check(options == [1, 60, 15, 4], f"relayed sockets: TCP keepalive 60 s / 15 s x 4 ({options})")


class RawServer:
    """Direct (public) TCP server: handler(sock, request head) per connection."""

    def __init__(self, handler):
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        self.handler = handler
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            client, _ = self.listener.accept()
            threading.Thread(target=self.handle, args=(client,), daemon=True).start()

    def handle(self, sock):
        with sock:
            head = b""
            try:
                while b"\r\n\r\n" not in head:
                    chunk = sock.recv(65536)
                    if not chunk:
                        return
                    head += chunk
                self.handler(sock, head.split(b"\r\n\r\n", 1)[0].decode("latin-1"))
            except OSError:
                pass


def header(head, name):
    for line in head.split("\r\n")[1:]:
        key, _, value = line.partition(":")
        if key.strip().lower() == name:
            return value.strip()
    return ""


def websocket(sock, head):
    seen = f"{header(head, 'connection')}|{header(head, 'upgrade')}"
    sock.sendall(f"HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
                 f"X-Seen: {seen}\r\n\r\n".encode())
    while data := sock.recv(65536):
        sock.sendall(data)


def keep_alive(sock, head):
    sock.sendall(b"HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\n"
                 b"Content-Length: 2\r\n\r\nok")
    while sock.recv(65536):  # keeps the connection open, like a pooling server
        pass


def threads(pid):
    return len(os.listdir(f"/proc/{pid}/task"))


def wait_for(condition, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.05)
    return condition()


def closed_within(sock, seconds):
    """True if the router closes this connection within `seconds`."""
    sock.settimeout(seconds)
    try:
        return sock.recv(4096) == b""
    except ConnectionResetError:
        return True
    except TimeoutError:
        return False


def main():
    socks = FakeSocks()
    direct = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Direct)
    direct_port = direct.server_address[1]
    threading.Thread(target=direct.serve_forever, daemon=True).start()
    try:
        unit_checks()
        hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
        router, port, ready_r, stderr_path = start_router(  # soft limit below hard: serve raises it
            socks.port, f"127.0.0.1\ndomain={DOMAIN}\n",
            preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (256, hard)))
        run_checks(router, port, ready_r, socks, direct_port, stderr_path)
        no_domain_checks(FakeSocks(), direct_port)  # the first proxy was shut down
        handshake_checks()
        fd_limit_checks(direct_port)
    finally:
        for router in ROUTERS:
            router.kill()
            router.wait()
    if failed:
        print(f"\n{failed} router checks FAILED ({checks} passed).")
        sys.exit(1)
    print(f"\nAll {checks} router checks passed.")


def handshake_checks():
    print("==> clients that never finish their request (handshake timeout 1 s)")
    router, port, ready_r, _ = start_router(free_port(), f"127.0.0.1\ndomain={DOMAIN}\n", handshake=1)
    check(os.read(ready_r, 16) == b"\n", "ready")
    idle = socket.create_connection(("127.0.0.1", port))
    check(closed_within(idle, 3), "a client that sends nothing is closed after the timeout (idle 3 s)")
    idle.close()
    slow = socket.create_connection(("127.0.0.1", port))
    started, closed = time.monotonic(), False
    try:
        for _ in range(30):  # one header byte every 0.1 s: each read is quick, the request never ends
            slow.sendall(b"G")
            time.sleep(0.1)
    except OSError:
        closed = True
    if not closed:
        closed = closed_within(slow, 0.5)
    check(closed and time.monotonic() - started < 2.5, "the timeout covers the whole request, not each read")
    slow.close()


def fd_limit_checks(direct_port):
    print("==> out of file descriptors")
    router, port, ready_r, stderr_path = start_router(
        free_port(), "127.0.0.1\n", handshake=4,
        preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (32, 32)))
    check(os.read(ready_r, 16) == b"\n", "ready with 32 file descriptors")
    clients = [socket.create_connection(("127.0.0.1", port)) for _ in range(45)]
    time.sleep(1.5)
    check(router.poll() is None, "keeps running when accept() fails")
    for sock in clients:
        sock.close()
    time.sleep(4.5)  # the idle ones time out; the backlog drains
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": f"http://127.0.0.1:{port}"}))
    with opener.open(f"http://127.0.0.1:{direct_port}/after", timeout=20) as response:
        check(json.loads(response.read())["via"] == "direct", "serves again once descriptors are free")
    with open(stderr_path) as handle:
        lines = [line for line in handle if "file descriptors" in line]
    check(len(lines) == 1, f"logged once, not per failed accept ({len(lines)} lines)")


def no_domain_checks(socks, direct_port):
    print("==> TAILNET_DOMAIN unset: Hermes's router routes Tailscale IPs only")
    router, port, ready_r, stderr_path = start_router(socks.port, "127.0.0.1\n")
    check(os.read(ready_r, 16) == b"\n", "ready")
    proxy = f"http://127.0.0.1:{port}"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy}))
    with opener.open("http://100.101.102.104:8000/", timeout=20) as response:
        check(json.loads(response.read())["via"] == "tailnet", "100.x IP -> SOCKS proxy")
    count = len(socks.targets)
    try:
        opener.open(f"http://peer.{DOMAIN}:8000/", timeout=30)
        code, body = 200, ""
    except urllib.error.HTTPError as error:
        code, body = error.code, error.read().decode()
    check(code == 502 and "tried directly" in body and len(socks.targets) == count,
          "*.ts.net name -> tried directly, not sent to the proxy")
    time.sleep(0.3)
    with open(stderr_path) as handle:
        log = handle.read()
    check("TAILNET_DOMAIN is not set: Hermes reaches tailnet machines by 100.x IP only" in log,
          "startup warning explains that names need TAILNET_DOMAIN")


def run_checks(router, port, ready_r, socks, direct_port, stderr_path):
    print("==> tailnet serve: startup")
    ready = os.read(ready_r, 16)  # blocks until the router reports readiness (or dies)
    check(ready == b"\n", "readiness: one newline on the notification fd")
    with socket.create_connection(("127.0.0.1", port), timeout=2):
        pass
    check(True, f"listening on 127.0.0.1:{port} as soon as it reports ready")
    check(router.poll() is None, "keeps running")

    proxy = f"http://127.0.0.1:{port}"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy, "https": proxy}))

    def get(url, **headers):
        with opener.open(urllib.request.Request(url, headers=headers), timeout=20) as response:
            return json.loads(response.read())

    print("==> routing (HTTP proxy, as urllib/httpx use it through HTTP(S)_PROXY)")
    reply = get("http://peer.example.ts.net:8000/x?y=1", Authorization=SECRET)
    check(reply["via"] == "tailnet" and reply["target"] == ["peer.example.ts.net", 8000],
          "*.ts.net name -> SOCKS proxy, sent as a name (MagicDNS on the tailscale side)")
    check(reply["request"] == "GET /x?y=1 HTTP/1.1", f"origin-form request line upstream: {reply['request']}")
    names = [h.split(":", 1)[0].lower() for h in reply["headers"]]
    check("connection: close" in [h.lower() for h in reply["headers"]] and "proxy-connection" not in names,
          "one request per connection (Connection: close), proxy headers dropped")
    reply = get("http://100.101.102.103:8000/")
    check(reply["via"] == "tailnet" and socks.targets[-1] == (1, "100.101.102.103", 8000),
          "100.x Tailscale IP -> SOCKS proxy")
    count = len(socks.targets)
    reply = get(f"http://127.0.0.1:{direct_port}/public")
    check(reply == {"via": "direct", "path": "/public"} and len(socks.targets) == count,
          "other destination -> connected directly, proxy not used")
    reply = get(f"http://localhost:{direct_port}/")
    check(reply["via"] == "direct", "names that are not *.ts.net -> directly")
    count = len(socks.targets)
    try:
        get("http://node.other-tailnet.ts.net:8000/")
        code, body = 200, ""
    except urllib.error.HTTPError as error:
        code, body = error.code, error.read().decode()
    check(code == 502 and "tried directly" in body and len(socks.targets) == count,
          "another tailnet's *.ts.net name (e.g. Funnel) -> tried directly, never sent to the proxy")

    print("==> CONNECT (HTTPS through HTTPS_PROXY)")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(b"CONNECT arch-server.example.ts.net:443 HTTP/1.1\r\nHost: arch-server.example.ts.net:443\r\n\r\n")
        answer = sock.recv(4096)
        check(answer.startswith(b"HTTP/1.1 200"), "CONNECT to a *.ts.net name -> 200 Connection Established")
        sock.sendall(b"tls-bytes")
        check(read_exact(sock, 9) == b"tls-bytes" and socks.targets[-1] == (3, "arch-server.example.ts.net", 443),
              "tunnel goes through the SOCKS proxy")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(b"CONNECT [fd7a:115c:a1e0::1]:443 HTTP/1.1\r\n\r\n")
        check(sock.recv(4096).startswith(b"HTTP/1.1 200") and socks.targets[-1] == (4, "fd7a:115c:a1e0::1", 443),
              "CONNECT to a Tailscale IPv6 address -> SOCKS proxy")

    print("==> SOCKS5 clients")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        name = b"peer.example.ts.net"
        sock.sendall(b"\x05\x01\x00")
        check(read_exact(sock, 2) == b"\x05\x00", "SOCKS5 greeting")
        sock.sendall(b"\x05\x01\x00\x03" + bytes([len(name)]) + name + (8000).to_bytes(2, "big"))
        check(read_exact(sock, 10)[1] == 0, "SOCKS5 CONNECT to a *.ts.net name accepted")
        sock.sendall(b"GET / HTTP/1.0\r\n\r\n")
        check(b'"via": "tailnet"' in read_all(sock), "SOCKS5 *.ts.net -> SOCKS proxy")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(b"\x05\x01\x00")
        read_exact(sock, 2)
        sock.sendall(b"\x05\x01\x00\x01\x7f\x00\x00\x01" + direct_port.to_bytes(2, "big"))
        check(read_exact(sock, 10)[1] == 0, "SOCKS5 CONNECT to a public IP accepted")
        sock.sendall(b"GET /s HTTP/1.0\r\n\r\n")
        check(b'"via": "direct"' in read_all(sock), "SOCKS5 public -> directly")

    print("==> many concurrent, long-lived connections (LLM streaming)")
    tunnels = []
    for _ in range(60):
        sock = socket.create_connection(("127.0.0.1", port), timeout=20)
        sock.sendall(b"CONNECT stream.example.ts.net:443 HTTP/1.1\r\n\r\n")
        tunnels.append(sock)
    check(all(sock.recv(4096).startswith(b"HTTP/1.1 200") for sock in tunnels), "60 tunnels open at once")
    reply = get(f"http://127.0.0.1:{direct_port}/during")
    check(reply["via"] == "direct", "new requests still served while the tunnels stay open")
    time.sleep(1)
    for index, sock in enumerate(tunnels):
        sock.sendall(b"chunk-%03d" % index)
    check(all(read_exact(sock, 9) == b"chunk-%03d" % index for index, sock in enumerate(tunnels)),
          "every tunnel still relays after idling")
    for sock in tunnels:
        sock.close()

    print("==> plain HTTP forwarding (HTTP_PROXY)")
    ws = RawServer(websocket)
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(f"GET http://127.0.0.1:{ws.port}/chat HTTP/1.1\r\nHost: 127.0.0.1:{ws.port}\r\n"
                     "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
                     "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nProxy-Connection: keep-alive\r\n\r\n".encode())
        answer = sock.recv(4096).decode("latin-1")
        check(answer.startswith("HTTP/1.1 101") and header(answer, "x-seen") == "Upgrade|websocket",
              f"ws:// upgrade: Connection: Upgrade and Upgrade kept, no close (server saw '{header(answer, 'x-seen')}')")
        sock.sendall(b"frame-1")
        check(read_exact(sock, 7) == b"frame-1", "ws:// upgrade: the connection then relays both ways")
    pooled = RawServer(keep_alive)
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(f"GET http://127.0.0.1:{pooled.port}/ HTTP/1.1\r\nHost: x\r\nConnection: keep-alive\r\n\r\n".encode())
        answer = b""
        while b"\r\n\r\n" not in answer:
            answer += sock.recv(4096)
        head = answer.split(b"\r\n\r\n")[0].decode("latin-1")
        check(header(head, "connection") == "close" and "keep-alive" not in head.lower(),
              "response head says Connection: close (one request per connection), even from a keep-alive server")

    print("==> connection lifetime")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(b"CONNECT eof.example.ts.net:443 HTTP/1.1\r\n\r\n")
        check(sock.recv(4096).startswith(b"HTTP/1.1 200"), "half-close: tunnel open")
        sock.sendall(b"hello")
        sock.shutdown(socket.SHUT_WR)
        check(read_all(sock) == b"got:5", "half-close: the client's EOF reaches the server, its answer still comes back")
    time.sleep(0.5)
    baseline = threads(router.pid)
    sock = socket.create_connection(("127.0.0.1", port), timeout=10)
    sock.sendall(b"CONNECT rst.example.ts.net:443 HTTP/1.1\r\n\r\n")
    check(sock.recv(4096).startswith(b"HTTP/1.1 200"), "dead peer: tunnel open")
    sock.sendall(b"x")  # the server side then dies with a reset; this client stays open and silent
    check(closed_within(sock, 3), "dead peer: the router closes the other side too")
    check(wait_for(lambda: threads(router.pid) <= baseline, 3),
          f"dead peer: both relay threads end (threads {threads(router.pid)}, before {baseline})")
    sock.close()
    with open(f"/proc/{router.pid}/limits") as handle:
        files = next(line.split()[3:5] for line in handle if line.startswith("Max open files"))
    check(files[0] == files[1], f"open files limit raised to the hard limit ({files[0]})")

    print("==> failures")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(f"CONNECT 127.0.0.1:{port} HTTP/1.1\r\n\r\n".encode())
        check(sock.recv(4096).startswith(b"HTTP/1.1 502"), "CONNECT to the router itself -> 502 (no loop)")
    for alias in ("0.0.0.0", "localhost", "[::ffff:127.0.0.1]"):
        with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
            sock.sendall(f"CONNECT {alias}:{port} HTTP/1.1\r\n\r\n".encode())
            answer = sock.recv(4096)
        check(answer.startswith(b"HTTP/1.1 502"), f"CONNECT {alias}:{port} (also this router) -> 502")
    bad = "a" * 64 + ".example.ts.net"  # label too long for IDNA
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(f"CONNECT {bad}:443 HTTP/1.1\r\n\r\n".encode())
        check(sock.recv(4096).startswith(b"HTTP/1.1 502"), "CONNECT to an invalid tailnet name -> 502")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(b"\x05\x01\x00")
        read_exact(sock, 2)
        sock.sendall(b"\x05\x01\x00\x03" + bytes([len(bad)]) + bad.encode() + (443).to_bytes(2, "big"))
        check(read_exact(sock, 10)[1] != 0, "SOCKS5 CONNECT to an invalid tailnet name -> SOCKS error reply")
    socks.deny.add("denied.example.ts.net")
    try:
        get("http://denied.example.ts.net:8000/", Authorization=SECRET)
        check(False, "denied tailnet destination should fail")
    except urllib.error.HTTPError as error:
        body = error.read().decode()
        check(error.code == 502 and "cannot reach denied.example.ts.net:8000 on the tailnet" in body
              and "access rules" in body, "denied by access rules -> 502 with the readable error")
    socks.listener.shutdown(socket.SHUT_RDWR)  # the tailscale service goes away
    socks.listener.close()
    time.sleep(0.2)
    reply = get(f"http://127.0.0.1:{direct_port}/still")
    check(reply["via"] == "direct", "proxy down: public traffic still works (connected directly)")
    for _ in range(5):
        try:
            get("http://peer.example.ts.net:8000/", Authorization=SECRET)
            check(False, "tailnet destination should fail while the proxy is down")
        except urllib.error.HTTPError as error:
            body = error.read().decode()
            assert error.code == 502 and "proxy not reachable" in body, body
    check(True, "proxy down: tailnet destinations -> 502 'proxy not reachable ...'")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        sock.sendall(b"CONNECT peer.example.ts.net:443 HTTP/1.1\r\n\r\n")
        check(sock.recv(4096).startswith(b"HTTP/1.1 502"), "proxy down: CONNECT to a tailnet name -> 502")
    try:
        get("http://no-such-host.invalid/")
        code = 200
    except urllib.error.HTTPError as error:
        code = error.code
    check(code == 502, "unresolvable public name -> 502")
    check(router.poll() is None, "router still running after the failures")

    print("==> logs")
    time.sleep(0.5)
    with open(stderr_path) as handle:
        log = handle.read()
    lines = [line for line in log.splitlines() if line.strip()]
    check(len(lines) >= 1 and "routing Hermes traffic on 127.0.0.1" in lines[0], "one startup line")
    failures = lines[1:]
    check(sum("peer.example.ts.net" in line or "proxy not reachable" in line for line in failures) == 1,
          f"6 identical tailnet failures -> 1 log line (got {len(failures)} failure lines)")
    check(sum("denied.example.ts.net:8000" in line for line in failures) == 1, "denied tailnet connection logged once")
    check(not any("no-such-host" in line or "127.0.0.1:%d" % direct_port in line for line in failures),
          "public destinations are not logged")
    check(SECRET not in log and "/x?y=1" not in log, "request contents (headers, paths) are never logged")

    print("==> stop")
    router.send_signal(signal.SIGTERM)
    try:
        router.wait(timeout=5)
        stopped = True
    except subprocess.TimeoutExpired:
        stopped = False
    check(stopped, "SIGTERM stops it (s6 down)")


if __name__ == "__main__":
    main()
