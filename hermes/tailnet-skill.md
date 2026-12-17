---
name: tailnet-access
description: Reach machines on the user's Tailscale tailnet (HTTP, SSH, TCP).
version: 1.1.0
author: hermes-agent-tailscale-railway
license: MIT
platforms: [linux]
---

# Reaching the user's tailnet

Machines on the user's Tailscale tailnet are reachable from this container by
100.x IP, and by name under the tailnet's domain when TAILNET_DOMAIN is set
(`tailnet status` shows it). HTTP(S) clients that honor the HTTP(S)_PROXY
variables (`curl`, Python urllib/httpx/requests) work as is; aiohttp without
`trust_env=True`, stdio MCP servers and Node `fetch` do not. The `tailnet`
command always works, also when the user set their own proxy variables:

- HTTP: `tailnet curl http://device.tailnet-name.ts.net:8080/`
- SSH and files: `tailnet ssh user@device.tailnet-name.ts.net`, `tailnet scp ...`
  (plain `ssh` also works for `*.ts.net` names and 100.x IPs)
- Programs that honor only ALL_PROXY (SOCKS): `tailnet env <command> ...`
- Check the connection: `tailnet status`

Rules:

- Use full names under the tailnet's domain or 100.x IPs. Short names are not
  supported, and other `*.ts.net` names are public sites, not the tailnet.
- ICMP ping does not work. Check a machine with a TCP or HTTP request instead.
- If a machine can't be reached, the user's Tailscale access rules may not
  allow it, or nothing listens on that port. Tell the user; do not scan.
- Ask the user for device names and ports rather than guessing.
