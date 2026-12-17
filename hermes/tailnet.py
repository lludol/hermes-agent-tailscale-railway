#!/usr/bin/python3 -I
"""tailnet: reach other machines on your Tailscale tailnet from Hermes.

Installed as /usr/local/bin/tailnet when TAILNET_ACCESS=on. The tailscale
service runs a SOCKS5 proxy that also reaches the public internet, so this tool
sends only tailnet destinations to it (*.ts.net names and Tailscale IPs);
everything else is connected directly. `curl` and `env` do that with a small
router on 127.0.0.1 that lives as long as the command.

`tailnet serve` runs the same router on 127.0.0.1:1081 until killed. It is the
s6 service tailnet-router; Hermes's own processes reach it through the
HTTP(S)_PROXY variables that cont-init sets (see /opt/railway/tailnet-init.sh).

This routing is a convenience, not a security boundary: what Hermes can reach
is decided by the Tailscale access rules.

Python, because the Hermes image ships no SOCKS-capable netcat.
"""
import ipaddress
import os
import select
import signal
import socket
import subprocess
import sys
import threading
import time
from urllib.parse import urlsplit

CONFIG = "/etc/hermes-tailnet.conf"  # one line: the proxy host
SELF = "/usr/local/bin/tailnet"
SOCKS_PORT = 1055
ROUTER_PORT = 1081  # `tailnet serve`; keep in sync with tailnet-init.sh and tailnet-router/run
CONNECT_TIMEOUT = 30
HANDSHAKE_TIMEOUT = 30  # for the client to send its proxy request
LOCAL_PORTS = set()  # this process's own router ports, never a destination
TAILNET_NETS = [ipaddress.ip_network(n) for n in ("100.64.0.0/10", "fd7a:115c:a1e0::/48")]
USAGE = """usage:
  tailnet curl <curl args...>   curl, e.g. tailnet curl http://device.tailnet.ts.net:8080/
  tailnet ssh <ssh args...>     ssh to a tailnet machine
  tailnet scp <scp args...>     scp from or to a tailnet machine
  tailnet env <command...>      run a command with proxy variables set
  tailnet status                check that the proxy answers
Use full *.ts.net names or Tailscale 100.x IPs. ICMP ping does not work."""


class TailnetError(Exception):
    pass


class TailnetUnreachable(TailnetError):
    """A tailnet destination could not be reached (proxy down or refused)."""


def warn(message):
    print(f"tailnet: {message}", file=sys.stderr, flush=True)


def proxy_host():
    try:
        with open(CONFIG, encoding="ascii") as handle:
            return handle.read().strip()
    except FileNotFoundError:
        raise TailnetError(
            "outbound tailnet access is off. Set TAILNET_ACCESS=on on the tailscale "
            "service and redeploy it and hermes."
        ) from None


def is_tailnet(host):
    host = host.strip("[]").rstrip(".").lower()
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return host.endswith(".ts.net")
    # 100.100.100.100 is each device's own Tailscale service, not a tailnet machine.
    return str(address) != "100.100.100.100" and any(address in net for net in TAILNET_NETS)


def read_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise TailnetError("connection closed by the other side")
        data += chunk
    return data


def open_proxy():
    """Connect to the SOCKS5 proxy and complete the greeting."""
    host = proxy_host()
    try:
        sock = socket.create_connection((host, SOCKS_PORT), timeout=CONNECT_TIMEOUT)
        sock.sendall(b"\x05\x01\x00")
        if read_exact(sock, 2) != b"\x05\x00":
            raise TailnetError("unexpected answer")
    except (OSError, TailnetError) as error:
        raise TailnetError(
            f"proxy not reachable at {host}:{SOCKS_PORT} ({error}). Check that TAILNET_ACCESS=on "
            "on the tailscale service and that the service is running."
        ) from None
    return sock


def dial(host, port):
    """Open a TCP connection: through the proxy for tailnet hosts, else direct."""
    host = host.strip("[]")
    if not is_tailnet(host):
        if port in LOCAL_PORTS and is_loopback(host):
            raise TailnetError(f"{host}:{port} is this router; not connecting it to itself")
        try:
            sock = socket.create_connection((host, port), timeout=CONNECT_TIMEOUT)
        except OSError as error:
            raise TailnetError(
                f"cannot reach {host}:{port} ({error}). It is not a tailnet address, so it was "
                "tried directly; for tailnet machines use the full *.ts.net name or 100.x IP."
            ) from None
        sock.settimeout(None)
        return sock
    try:
        sock = open_proxy()
    except TailnetError as error:
        raise TailnetUnreachable(str(error)) from None
    try:
        try:
            address = ipaddress.ip_address(host)
            target = bytes([1 if address.version == 4 else 4]) + address.packed
        except ValueError:
            name = host.encode("idna")
            target = bytes([3, len(name)]) + name
        sock.sendall(b"\x05\x01\x00" + target + port.to_bytes(2, "big"))
        reply = read_exact(sock, 4)
        if reply[1] != 0:
            raise TailnetError(f"proxy error {reply[1]}")
        length = {1: 4, 4: 16}.get(reply[3]) or read_exact(sock, 1)[0]
        read_exact(sock, length + 2)
    except (OSError, TailnetError) as error:
        sock.close()
        raise TailnetUnreachable(
            f"cannot reach {host}:{port} on the tailnet ({error}). Check your Tailscale access "
            "rules and that the device listens on its tailnet interface."
        ) from None
    sock.settimeout(None)
    return sock


def is_loopback(host):
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return host.rstrip(".").lower() == "localhost"
    return address.is_loopback or address.is_unspecified


def pipe(source, sink):
    try:
        while True:
            data = source.recv(65536)
            if not data:
                break
            sink.sendall(data)
    except OSError:
        pass
    try:
        sink.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def relay(left, right):
    left.settimeout(None)
    thread = threading.Thread(target=pipe, args=(right, left), daemon=True)
    thread.start()
    pipe(left, right)
    thread.join()
    right.close()


# ---- local router -----------------------------------------------------------
def serve_socks(client):
    count = read_exact(client, 2)[1]
    read_exact(client, count)
    client.sendall(b"\x05\x00")
    _, command, _, kind = read_exact(client, 4)
    if kind == 1:
        host = socket.inet_ntop(socket.AF_INET, read_exact(client, 4))
    elif kind == 4:
        host = socket.inet_ntop(socket.AF_INET6, read_exact(client, 16))
    else:
        host = read_exact(client, read_exact(client, 1)[0]).decode("idna")
    port = int.from_bytes(read_exact(client, 2), "big")
    zero = b"\x00\x01\x00\x00\x00\x00\x00\x00"
    try:
        if command != 1:
            raise TailnetError("only TCP connections are supported")
        upstream = dial(host, port)
    except TailnetError:
        client.sendall(b"\x05\x05" + zero)
        raise
    client.sendall(b"\x05\x00" + zero)
    relay(client, upstream)


def serve_http(client):
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = client.recv(65536)
        if not chunk or len(head) > 65536:
            return
        head += chunk
    head, rest = head.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    method, url, version = lines[0].split(" ", 2)
    connect = method == "CONNECT"
    parts = urlsplit("//" + url if connect else url)
    try:
        upstream = dial(parts.hostname or "", parts.port or (443 if connect else 80))
    except TailnetError as error:
        body = f"tailnet: {error}\n".encode()
        client.sendall(
            b"HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain; charset=utf-8\r\n"
            b"Connection: close\r\nContent-Length: %d\r\n\r\n%s" % (len(body), body)
        )
        raise
    if connect:
        client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
    else:
        # One request per connection, so the next one is routed on its own.
        path = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
        headers = [h for h in lines[1:] if not h.lower().startswith(("proxy-", "connection:"))]
        request = [f"{method} {path} {version}", *headers, "Connection: close", "", ""]
        upstream.sendall("\r\n".join(request).encode("latin-1"))
    upstream.sendall(rest)
    relay(client, upstream)


def handle(client, report=warn):
    with client:
        try:
            client.settimeout(HANDSHAKE_TIMEOUT)
            first = client.recv(1, socket.MSG_PEEK)
            if first:
                (serve_socks if first == b"\x05" else serve_http)(client)
        except TailnetError as error:
            report(error)
        except (OSError, ValueError):
            pass


def start_router():
    listener = socket.create_server(("127.0.0.1", 0))
    LOCAL_PORTS.add(listener.getsockname()[1])

    def accept():
        while True:
            client, _ = listener.accept()
            threading.Thread(target=handle, args=(client,), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()
    return listener.getsockname()[1]


def run(command, env):
    try:
        child = subprocess.Popen(command, env=env)
    except OSError as error:
        warn(f"cannot run {command[0]}: {error.strerror}")
        return 127
    signal.signal(signal.SIGINT, signal.SIG_IGN)  # the terminal signals the child too
    signal.signal(signal.SIGTERM, lambda number, _: child.send_signal(number))
    code = child.wait()
    return code if code >= 0 else 128 - code


def routed_env(port):
    env = dict(os.environ)
    for name, scheme in (("ALL_PROXY", "socks5h"), ("HTTP_PROXY", "http"), ("HTTPS_PROXY", "http")):
        env[name] = env[name.lower()] = f"{scheme}://127.0.0.1:{port}"
    env.pop("NO_PROXY", None)
    env.pop("no_proxy", None)
    return env


# ---- persistent router for Hermes itself (`tailnet serve`) -------------------
class FailureLog:
    """Log failed tailnet connections: one line each, and the same line at most
    once a minute. Public destinations are not logged (the client gets the error),
    and neither is anything the client sent."""

    def __init__(self, interval=60):
        self.interval = interval
        self.lock = threading.Lock()
        self.last = {}

    def __call__(self, error):
        if not isinstance(error, TailnetUnreachable):
            return
        message, now = str(error), time.monotonic()
        with self.lock:
            if now - self.last.get(message, now - self.interval) < self.interval:
                return
            if len(self.last) >= 256:
                self.last.clear()
            self.last[message] = now
        warn(message)


def serve(ready_fd=None):
    """Route connections on 127.0.0.1:ROUTER_PORT until killed. Writes a newline
    to ready_fd (s6 readiness notification) once the socket listens."""
    try:
        listener = socket.create_server(("127.0.0.1", ROUTER_PORT), backlog=128)
    except OSError as error:
        raise TailnetError(f"cannot listen on 127.0.0.1:{ROUTER_PORT} ({error.strerror})") from None
    LOCAL_PORTS.add(ROUTER_PORT)
    threading.stack_size(512 * 1024)  # two threads per connection; they need little stack
    report = FailureLog()
    if ready_fd is not None:
        os.write(ready_fd, b"\n")
        os.close(ready_fd)
    warn(f"routing Hermes traffic on 127.0.0.1:{ROUTER_PORT}: *.ts.net and Tailscale IPs "
         "through the tailscale service, everything else directly")
    while True:
        try:
            client, _ = listener.accept()
        except OSError:  # e.g. out of file descriptors: back off, keep serving
            time.sleep(0.1)
            continue
        try:
            threading.Thread(target=handle, args=(client, report), daemon=True).start()
        except RuntimeError:  # cannot start a thread
            client.close()


# ---- ProxyCommand for ssh ----------------------------------------------------
def connect(host, port):
    sock = dial(host, port)
    sources = [sock, sys.stdin.fileno()]
    while True:
        for ready in select.select(sources, [], [])[0]:
            if ready is sock:
                data = sock.recv(65536)
                if not data:
                    return 0
                while data:
                    data = data[os.write(sys.stdout.fileno(), data):]
            else:
                data = os.read(ready, 65536)
                if data:
                    sock.sendall(data)
                else:
                    sock.shutdown(socket.SHUT_WR)
                    sources.remove(ready)


def main(args):
    command, rest = (args[0], args[1:]) if args else ("help", [])
    if command == "status":
        open_proxy().close()
        print(f"tailnet: OK. Proxy {proxy_host()}:{SOCKS_PORT} answers; access rules decide what you can reach.")
        return 0
    if command == "curl" and rest:
        proxy_host()
        port = start_router()
        return run(["curl", "--proxy", f"socks5h://127.0.0.1:{port}", "--noproxy", "", *rest], os.environ)
    if command == "env" and rest:
        proxy_host()
        return run(rest, routed_env(start_router()))
    if command in ("ssh", "scp") and rest:
        proxy_host()
        option = f"ProxyCommand={SELF} connect --tailnet-only %h %p"
        os.execvp(command, [command, "-o", option, *rest])
    if command == "serve" and (not rest or (len(rest) == 2 and rest[0] == "--ready-fd")):
        serve(int(rest[1]) if rest else None)
    if command == "connect" and len(rest) in (2, 3):
        host, port = rest[-2], int(rest[-1])
        if rest[0] == "--tailnet-only" and not is_tailnet(host):
            raise TailnetError(f"{host} is not a tailnet address. Use the full *.ts.net name or 100.x IP.")
        return connect(host, port)
    print(USAGE, file=sys.stdout if command in ("help", "-h", "--help") else sys.stderr)
    return 0 if command in ("help", "-h", "--help") else 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except TailnetError as error:
        warn(error)
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(130)
