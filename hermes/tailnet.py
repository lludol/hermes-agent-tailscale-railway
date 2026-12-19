#!/usr/bin/python3 -I
"""tailnet: reach other machines on your Tailscale tailnet from Hermes.

Installed as /usr/local/bin/tailnet when TAILNET_ACCESS=on. The tailscale
service runs a SOCKS5 proxy that also reaches the public internet, so this tool
sends only destinations on the user's own tailnet to it: Tailscale IPs, and
names under TAILNET_DOMAIN (the tailnet's MagicDNS suffix, e.g. tail1234.ts.net).
Other *.ts.net names (e.g. Funnel nodes of other tailnets) and everything else
are connected directly. `curl` and `env` do that with a small router on
127.0.0.1 that lives as long as the command.

Without TAILNET_DOMAIN, the `tailnet` command still sends every *.ts.net name
to the proxy (as before the variable existed) and prints a hint, while
`tailnet serve` routes Tailscale IPs only.

`tailnet serve` runs the same router on 127.0.0.1:1081 until killed. It is the
s6 service tailnet-router; Hermes's own processes reach it through the
HTTP(S)_PROXY variables (see /opt/railway/tailnet-init.sh and tailnet-router/run).

This routing is a convenience, not a security boundary: what Hermes can reach
is decided by the Tailscale access rules.

Python, because the Hermes image ships no SOCKS-capable netcat.
"""
import errno
import ipaddress
import os
import resource
import select
import signal
import socket
import subprocess
import sys
import threading
import time
from urllib.parse import urlsplit

# Line 1: the proxy host. Then optional key=value lines: domain=<TAILNET_DOMAIN>.
CONFIG = "/etc/hermes-tailnet.conf"
SELF = "/usr/local/bin/tailnet"
SOCKS_PORT = 1055
ROUTER_PORT = 1081  # `tailnet serve`; keep in sync with tailnet-init.sh and tailnet-router/run
CONNECT_TIMEOUT = 30
HANDSHAKE_TIMEOUT = 30  # for the client to send its whole proxy request
HEAD_LIMIT = 65536  # request and response heads
KEEPALIVE = (60, 15, 4)  # idle s, interval s, probes: a dead peer is dropped after ~2 min
LISTENERS = set()  # (address, port) of this process's routers, never a destination
HOP_BY_HOP = (b"connection:", b"keep-alive:", b"proxy-connection:")
TAILNET_NETS = [ipaddress.ip_network(n) for n in ("100.64.0.0/10", "fd7a:115c:a1e0::/48")]
# Each device's own Tailscale services (Quad100 and its IPv6 DNS), not tailnet machines.
NOT_PEERS = {ipaddress.ip_address(a) for a in ("100.100.100.100", "fd7a:115c:a1e0::53")}
# Without TAILNET_DOMAIN: True routes any *.ts.net name (the explicit `tailnet`
# command, backward compatible); `tailnet serve` sets it to False (IPs only).
ANY_TS_NET_WITHOUT_DOMAIN = True
hinted = False
USAGE = """usage:
  tailnet curl <curl args...>   curl, e.g. tailnet curl http://device.tailnet.ts.net:8080/
  tailnet ssh <ssh args...>     ssh to a tailnet machine
  tailnet scp <scp args...>     scp from or to a tailnet machine
  tailnet env <command...>      run a command with proxy variables set
  tailnet status                check that the proxy answers
  tailnet serve                 the router for Hermes's own connections (s6 service tailnet-router)
Use names under your tailnet's domain (TAILNET_DOMAIN) or Tailscale 100.x IPs.
ICMP ping does not work."""


class TailnetError(Exception):
    pass


class TailnetUnreachable(TailnetError):
    """A tailnet destination could not be reached (proxy down or refused)."""


def warn(message):
    print(f"tailnet: {message}", file=sys.stderr, flush=True)


def read_config():
    """(proxy host, tailnet domain or "") from CONFIG."""
    try:
        with open(CONFIG, encoding="ascii") as handle:
            lines = handle.read().splitlines()
    except FileNotFoundError:
        raise TailnetError(
            "outbound tailnet access is off. Set TAILNET_ACCESS=on on the tailscale "
            "service and redeploy it and hermes."
        ) from None
    settings = dict(line.split("=", 1) for line in lines[1:] if "=" in line)
    domain = settings.get("domain", "").strip().rstrip(".").lower()
    return (lines[0].strip() if lines else ""), domain


def proxy_host():
    return read_config()[0]


def tailnet_domain():
    try:
        return read_config()[1]
    except TailnetError:
        return ""


def hint_domain():
    global hinted
    if not hinted:
        hinted = True
        warn("TAILNET_DOMAIN is not set, so any *.ts.net name goes to the tailnet. Set it to your "
             "tailnet's domain (the tailscale service logs show it) to limit this to your tailnet.")


def is_tailnet(host):
    """True for the user's own tailnet: Tailscale IPs and names under TAILNET_DOMAIN."""
    host = host.strip("[]").rstrip(".").lower()
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        domain = tailnet_domain()
        if domain:
            return host == domain or host.endswith("." + domain)
        if ANY_TS_NET_WITHOUT_DOMAIN and host.endswith(".ts.net"):
            hint_domain()
            return True
        return False
    if address.version == 6 and address.ipv4_mapped:
        address = address.ipv4_mapped
    return address not in NOT_PEERS and any(address in net for net in TAILNET_NETS)


def tailnet_hint():
    domain = tailnet_domain()
    return f"a name under {domain} or a 100.x IP" if domain else "a full *.ts.net name or a 100.x IP"


def remaining(deadline):
    left = deadline - time.monotonic()
    if left <= 0:
        raise TimeoutError("the client did not finish its request in time")
    return left


def read_exact(sock, count, deadline=None):
    data = b""
    while len(data) < count:
        if deadline is not None:
            sock.settimeout(remaining(deadline))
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
        try:
            sock = socket.create_connection((host, port), timeout=CONNECT_TIMEOUT)
        except (OSError, UnicodeError) as error:  # UnicodeError: names IDNA cannot encode
            raise TailnetError(
                f"cannot reach {host}:{port} ({error}). It is not a tailnet address, so it was "
                f"tried directly; for tailnet machines use {tailnet_hint()}."
            ) from None
        if is_self(sock):
            sock.close()
            raise TailnetError(f"{host}:{port} is this router; not connecting it to itself")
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
            name = host.encode("idna")  # inside the outer try: a bad name closes the proxy socket
            if len(name) > 255:
                raise TailnetError("name too long") from None
            target = bytes([3, len(name)]) + name
        sock.sendall(b"\x05\x01\x00" + target + port.to_bytes(2, "big"))
        reply = read_exact(sock, 4)
        if reply[1] != 0:
            raise TailnetError(f"proxy error {reply[1]}")
        length = {1: 4, 4: 16}.get(reply[3]) or read_exact(sock, 1)[0]
        read_exact(sock, length + 2)
    except (OSError, TailnetError, UnicodeError) as error:
        sock.close()
        raise TailnetUnreachable(
            f"cannot reach {host}:{port} on the tailnet ({error}). Check your Tailscale access "
            "rules and that the device listens on its tailnet interface."
        ) from None
    sock.settimeout(None)
    return sock


def is_self(sock):
    """True if a direct connection reached one of this process's routers."""
    address, port = sock.getpeername()[:2]
    address = ipaddress.ip_address(address.split("%")[0])
    if address.version == 6 and address.ipv4_mapped:
        address = address.ipv4_mapped
    return (str(address), port) in LISTENERS


def keepalive(sock):
    """TCP keepalive, so a peer that vanished without a FIN or RST is noticed."""
    idle, interval, count = KEEPALIVE
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, idle)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, interval)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, count)
    except (OSError, AttributeError):
        pass


def shut(*socks, how=socket.SHUT_RDWR):
    for sock in socks:
        try:
            sock.shutdown(how)
        except OSError:
            pass


def pipe(source, sink):
    """Copy until EOF, then half-close (the other direction may go on). An error
    (reset, keepalive timeout) shuts both sockets so the other thread ends too."""
    try:
        while True:
            data = source.recv(65536)
            if not data:
                break
            sink.sendall(data)
    except OSError:
        shut(source, sink)
        return
    shut(sink, how=socket.SHUT_WR)


def close_response(source, sink):
    """Upstream -> client for a forwarded plain-HTTP request: mark the response
    `Connection: close` (one request per connection, so the client never sends
    a second request down a connection routed for the first), then copy."""
    buffer = b""
    try:
        while True:
            while b"\r\n\r\n" not in buffer and len(buffer) <= HEAD_LIMIT:
                chunk = source.recv(65536)
                if not chunk:
                    break
                buffer += chunk
            if b"\r\n\r\n" not in buffer:
                break  # EOF or an oversized head: pass it on unchanged
            head, buffer = buffer.split(b"\r\n\r\n", 1)
            status, *fields = head.split(b"\r\n")
            interim = status[9:10] == b"1"  # "HTTP/1.1 100 Continue": the final head follows
            fields = [field for field in fields if not field.lower().startswith(HOP_BY_HOP)]
            if not interim:
                fields.append(b"Connection: close")
            sink.sendall(b"\r\n".join([status, *fields, b"", b""]))
            if not interim:
                break
        if buffer:
            sink.sendall(buffer)
    except OSError:
        shut(source, sink)
        return
    pipe(source, sink)


def relay(left, right, response=pipe):
    """Copy both ways between the client (left) and upstream (right)."""
    for sock in (left, right):
        sock.settimeout(None)
        keepalive(sock)
    thread = threading.Thread(target=response, args=(right, left), daemon=True)
    thread.start()
    pipe(left, right)
    thread.join()
    right.close()


# ---- local router -----------------------------------------------------------
def serve_socks(client, deadline):
    count = read_exact(client, 2, deadline)[1]
    read_exact(client, count, deadline)
    client.sendall(b"\x05\x00")
    _, command, _, kind = read_exact(client, 4, deadline)
    if kind == 1:
        host = socket.inet_ntop(socket.AF_INET, read_exact(client, 4, deadline))
    elif kind == 4:
        host = socket.inet_ntop(socket.AF_INET6, read_exact(client, 16, deadline))
    else:
        host = read_exact(client, read_exact(client, 1, deadline)[0], deadline).decode("ascii", "replace")
    port = int.from_bytes(read_exact(client, 2, deadline), "big")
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


def serve_http(client, deadline):
    head = b""
    while b"\r\n\r\n" not in head:
        client.settimeout(remaining(deadline))
        chunk = client.recv(65536)
        if not chunk or len(head) > HEAD_LIMIT:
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
        upstream.sendall(rest)
        relay(client, upstream)
        return
    # One request per connection, so the next one is routed on its own; an
    # Upgrade (ws://) keeps its Connection header and becomes a tunnel.
    path = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")
    upgrade = any(h.lower().startswith("upgrade:") for h in lines[1:])
    headers = [h for h in lines[1:] if not h.lower().startswith(("proxy-", "connection:", "keep-alive:"))]
    request = [f"{method} {path} {version}", *headers, "Connection: Upgrade" if upgrade else "Connection: close", "", ""]
    upstream.sendall("\r\n".join(request).encode("latin-1") + rest)
    relay(client, upstream, pipe if upgrade else close_response)


def handle(client, report=warn):
    with client:
        try:
            deadline = time.monotonic() + HANDSHAKE_TIMEOUT  # for the whole request, not per read
            client.settimeout(HANDSHAKE_TIMEOUT)
            first = client.recv(1, socket.MSG_PEEK)
            if first:
                (serve_socks if first == b"\x05" else serve_http)(client, deadline)
        except TailnetError as error:
            report(error)
        except (OSError, ValueError):
            pass


def start_router():
    listener = socket.create_server(("127.0.0.1", 0))
    LISTENERS.add(listener.getsockname()[:2])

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
    global ANY_TS_NET_WITHOUT_DOMAIN
    ANY_TS_NET_WITHOUT_DOMAIN = False  # Hermes's own traffic: never guess names
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft != hard:
        try:  # each relayed connection holds two descriptors
            resource.setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
        except (ValueError, OSError):
            pass
    try:
        listener = socket.create_server(("127.0.0.1", ROUTER_PORT), backlog=128)
    except OSError as error:
        raise TailnetError(f"cannot listen on 127.0.0.1:{ROUTER_PORT} ({error.strerror})") from None
    LISTENERS.add(listener.getsockname()[:2])
    threading.stack_size(512 * 1024)  # two threads per connection; they need little stack
    report = FailureLog()
    if ready_fd is not None:
        os.write(ready_fd, b"\n")
        os.close(ready_fd)
    domain = tailnet_domain()
    names = f"names under {domain} and " if domain else ""
    warn(f"routing Hermes traffic on 127.0.0.1:{ROUTER_PORT}: {names}Tailscale IPs through the "
         "tailscale service, everything else directly")
    if not domain:
        warn("TAILNET_DOMAIN is not set: Hermes reaches tailnet machines by 100.x IP only. To use "
             "names, set TAILNET_DOMAIN on the tailscale service (its logs show the value) and "
             "redeploy both services.")
    logged = None
    while True:
        try:
            client, _ = listener.accept()
        except OSError as error:  # e.g. out of file descriptors: back off, keep serving
            if error.errno in (errno.EMFILE, errno.ENFILE) and (logged is None or time.monotonic() - logged >= 60):
                logged = time.monotonic()
                warn(f"out of file descriptors ({error.strerror}); new connections wait")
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
        domain = tailnet_domain()
        print(f"tailnet: names under {domain} and 100.x IPs go to the tailnet." if domain else
              "tailnet: TAILNET_DOMAIN is not set: Hermes's own connections reach 100.x IPs only; "
              "this command accepts any *.ts.net name.")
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
            raise TailnetError(f"{host} is not a tailnet address. Use {tailnet_hint()}.")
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
