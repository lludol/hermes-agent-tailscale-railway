# Deploy and Host Hermes Agent (Private via Tailscale) on Railway

[![Deploy on Railway](https://railway.com/button.svg)](https://railway.com/deploy/hermes-agent-private-via-tailscale?referralCode=QV1IIe&utm_medium=integration&utm_source=template&utm_campaign=generic)

Template: [railway.com/deploy/hermes-agent-private-via-tailscale](https://railway.com/deploy/hermes-agent-private-via-tailscale?referralCode=QV1IIe&utm_medium=integration&utm_source=template&utm_campaign=generic)

[Hermes Agent](https://github.com/NousResearch/hermes-agent) is the open-source, self-improving AI agent from Nous Research, with persistent memory, skills, a terminal, web search and scheduled (cron) jobs. This template runs your own Hermes on Railway, reachable **only from your Tailscale tailnet**, from **Hermes Desktop** or a browser. No public URL, nothing to configure.

## About Hosting Hermes Agent (Private via Tailscale)

Hermes runs as a long-lived **gateway**: it owns your chats, memory, cron jobs and the **Webapp** API that Hermes Desktop connects to. The template deploys two services:

- **hermes**: the official `nousresearch/hermes-agent` image, pinned by digest, with its data on a volume.
- **tailscale**: a Tailscale machine that joins your account with one click on a login link, serves `https://hermes.<your-tailnet>.ts.net` with a valid certificate, and forwards to Hermes over Railway's private network.

Neither service has a public domain. Sign-in stays on, and the only way in is your tailnet.

## Common Use Cases

- A personal, always-on AI agent you drive from Hermes Desktop on any of your machines
- Scheduled jobs that keep running while your laptop is closed
- A remote coding and research workspace with a terminal and files
- A private agent for a small trusted team sharing one tailnet

## Dependencies for Hermes Agent (Private via Tailscale) Hosting

- [Hermes Agent](https://github.com/NousResearch/hermes-agent), latest stable release
- [Tailscale](https://tailscale.com), latest stable release (userspace networking + `tailscale serve`)
- An LLM provider (Nous Portal, OpenRouter, Anthropic, OpenAI, …)
- [Hermes Desktop](https://hermesagent.com/docs/user-guide/desktop), or any browser

### Deployment Dependencies

- A [Tailscale](https://tailscale.com) account. The free plan is enough and no auth key is needed. The one admin setting is **HTTPS certificates**, enabled once per tailnet (step 3 of the setup).
- Hermes docs: [remote backends](https://hermesagent.com/docs/user-guide/desktop#connecting-to-a-remote-backend) and [Webapp sign-in](https://hermesagent.com/docs/user-guide/features/webapp-auth)
- A Railway **Hobby plan or higher**: the Hermes image (~4.7 GB) exceeds the Free and Trial 4 GB limit.

### Implementation Details

```
Desktop / browser --HTTPS (tailnet only)--> https://hermes.<tailnet>.ts.net
  tailscale service: tailscale serve --HTTP, private network--> hermes:9120
```

- With the optional [outbound access](#reach-your-other-devices-optional), hermes also opens connections to your tailnet, through a proxy on the tailscale service.
- **hermes** keeps the official entrypoint and s6 supervision. On each boot it writes the Webapp settings (`::`, port 9120) to `config.yaml`, then starts the gateway and its cron scheduler.
- **tailscale** runs in userspace mode (Railway has no TUN device). Its identity lives on a volume, so it reconnects by itself after restarts.

## Why Deploy Hermes Agent (Private via Tailscale) on Railway?

Railway is a singular platform to deploy your infrastructure stack. Railway will host your infrastructure so you don't have to deal with configuration, while allowing you to vertically and horizontally scale it.

By deploying Hermes Agent (Private via Tailscale) on Railway, you are one step closer to supporting a complete full-stack application with minimal burden. Host your servers, databases, AI agents, and more on Railway.

---

## Setup in 5 steps

**1. Deploy.** Click **Deploy**; there are no variables to fill in. The first build takes 3–5 minutes.

**2. Add the machine to your Tailscale account.** Open the **tailscale** service → **Deployments → View logs**, and open the link in the box:

```
[hermes-ts] ACTION NEEDED: add this machine to your Tailscale account.
[hermes-ts]     https://login.tailscale.com/a/...
```

Sign in to Tailscale. The link stays valid for 30 minutes. If it expires, **Redeploy** the tailscale service for a new one.

**3. Enable HTTPS** (once per tailnet). Open the [DNS page](https://login.tailscale.com/admin/dns) of the Tailscale admin console, check that **MagicDNS** is on, then under **HTTPS Certificates** click **Enable HTTPS**. The logs may also print a link that does the same. Without this, Hermes is not reachable.

**Your Hermes URL** is `https://hermes.<tailnet>.ts.net`. Get it from either place:

- **Tailscale**: on the [Machines page](https://login.tailscale.com/admin/machines), open the `hermes` machine, copy its full domain name (`hermes.<tailnet>.ts.net`) and put `https://` in front.
- **Railway logs**: copy it from the tailscale service's logs:

```
[hermes-ts]  Hermes is ready on your tailnet:
[hermes-ts]      https://hermes.<tailnet>.ts.net
```

If that message doesn't appear after enabling HTTPS, **Restart** the tailscale service.

**4. Connect** from a device on your tailnet:

- **Hermes Desktop**: **Settings → Machines → Add connection → Remote machine**. Gateway URL: your Hermes URL, then either **Session token** (paste `HERMES_DASHBOARD_SESSION_TOKEN`) or **Sign in** (`admin` and `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`). Both values are in the **hermes** service's Variables tab. Click **Test**, then **Save**.
- **Browser**: open your Hermes URL (with `https://`, plain `http://` is refused) and sign in with the same username and password.

The first request can take up to a minute while the certificate is issued.

**Then pick your model** in Desktop's settings, or just ask Hermes to set itself up. Everything else (timezone, platforms, skills) is configured from Hermes too and stored on the volume.

**5. Disable key expiry** (recommended). On the [Machines page](https://login.tailscale.com/admin/machines), open the `hermes` machine's menu and choose **Disable key expiry**. Otherwise Tailscale asks you to sign it in again after 180 days.

### Known limitation: browser automation

**Hermes' built-in browser doesn't work on Railway for now.** Railway doesn't allow the sandbox Chromium needs, and this template won't run Chromium without it. Web search and page reading still work. For browsing, add a [Browser Use](https://browser-use.com) or [Browserbase](https://www.browserbase.com) key in Hermes, or use a [Nous Portal](https://portal.nousresearch.com) subscription's browser.

---

## Railway variables

Nothing to change. The template generates the sign-in values on the **hermes** service:

| Variable | Use |
|---|---|
| `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | Username for browser and Desktop **Sign in** (`admin`) |
| `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | Password for browser and Desktop **Sign in** |
| `HERMES_DASHBOARD_SESSION_TOKEN` | Desktop **Session token** |
| `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | Keeps you signed in across restarts |

To change one, edit it and redeploy **hermes**.

---

## Reach your other devices (optional)

By default traffic only goes **into** Hermes. You can also let Hermes connect to other machines on your tailnet: HTTP APIs, SSH, any TCP service.

This covers Hermes itself too, not just the terminal: group chats with agents on other machines, MCP servers, model endpoints (e.g. Ollama) and webhooks on your tailnet work with your tailnet's names and 100.x IPs, as long as their HTTP(S) client honors the proxy variables (see the limitations below).

Only traffic to **your own** tailnet goes through Tailscale: its 100.x IPs and the names under your tailnet's domain (`TAILNET_DOMAIN`, e.g. `tail1234.ts.net`). Other `*.ts.net` names, such as other people's Funnel sites, and everything else connect directly.

**1. Turn it on.** On the **tailscale** service, set `TAILNET_ACCESS=on`, then redeploy **both** services. Your Hermes URL is unavailable for about a minute.

Then set your tailnet's domain so Hermes can use names: the tailscale service's logs show the exact line once it's ready (`TAILNET_DOMAIN=tail1234.ts.net`; it's also your tailnet's DNS name in the [admin console](https://login.tailscale.com/admin/dns)). Set it on the **tailscale** service and redeploy both services again. Until then, Hermes itself reaches tailnet machines by 100.x IP only, and the `tailnet` command accepts any `*.ts.net` name (and says so).

If you deployed before these options existed, add the missing ones yourself, exactly as written: on the **hermes** service,

```
TAILNET_ACCESS=${{tailscale.TAILNET_ACCESS}}
TAILNET_PROXY_HOST=${{tailscale.RAILWAY_PRIVATE_DOMAIN}}
TAILNET_DOMAIN=${{tailscale.TAILNET_DOMAIN}}
```

and on the **tailscale** service, `TAILNET_ACCESS` and `TAILNET_DOMAIN`.

**2. Limit what Hermes can reach.**

> **Warning:** Tailscale's default policy allows everything. Until you change it, Hermes can reach **every device** on your tailnet.

Define the tags in your [access controls](https://login.tailscale.com/admin/acls), **replace** the allow-all rule, and add what you need. In this example, `tag:server` is the machine Hermes may reach, on port 443 only:

```json
{
  "tagOwners": {
    "tag:hermes": ["autogroup:admin"],
    "tag:server": ["autogroup:admin"]
  },
  "grants": [
    { "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["*"] },
    { "src": ["autogroup:member"], "dst": ["tag:hermes"], "ip": ["tcp:443"] },
    { "src": ["tag:hermes"], "dst": ["tag:server"], "ip": ["tcp:443"] }
  ]
}
```

The first rule keeps your own devices talking to each other, and the second keeps Hermes reachable from them. Removing the allow-all rule also removes any other access you relied on, including to tagged machines: add rules for it.

If your policy file uses the older `acls` form, the last rule is `{ "action": "accept", "src": ["tag:hermes"], "dst": ["tag:server:443"] }`.

Then put the tags on your machines, either way:

- **Admin console** (after sign-in): on the [Machines page](https://login.tailscale.com/admin/machines), open the `hermes` machine's menu, choose **Edit tags** and add `tag:hermes`. Tag the other machine `tag:server` the same way.
- **Auth key** (before the first sign-in): generate an [auth key](https://login.tailscale.com/admin/settings/keys) with the tag `tag:hermes` and set it as `TS_AUTHKEY` on the **tailscale** service. It replaces the login link.

**3. Test it** from the Hermes terminal, or ask Hermes in chat:

```sh
tailnet status
tailnet curl https://<device>.<tailnet>.ts.net:<port>/
```

| Command | Use |
|---|---|
| `tailnet curl <url>` | HTTP requests |
| `tailnet ssh user@<device>.<tailnet>.ts.net` | SSH. Plain `ssh`, `scp` and `git` also work with your tailnet's names and 100.x IPs |
| `tailnet scp <file> user@<device>.<tailnet>.ts.net:` | Copy files |
| `tailnet env <command>` | Any program that honors `ALL_PROXY`, `HTTP_PROXY` or `HTTPS_PROXY` |
| `tailnet status` | Check that the proxy answers |

For SSH, Hermes needs its own key: run `ssh-keygen` in the Hermes terminal and add the public key to the other machine.

Hermes also gets a `tailnet-access` skill that tells it how to use these.

**Group chats with agents on your other machines.** In Hermes Desktop, add both machines under **Settings → Machines**, make this Hermes the active machine, then open **New group chat** and pick agents from both. The group chat runs on this Hermes; the other machine's agent takes its turns on its own machine. The other machine lends its agent through its own Hermes gateway, which needs:

- the API server platform enabled,
- `gateway.room_link_url` set to an HTTPS address this Hermes can reach on your tailnet, for example a `tailscale serve` port on that machine pointing at its API server (`https://<device>.<tailnet>.ts.net:8443`),
- approvals not set to `off`.

The New group chat dialog names any missing piece. Your access rules must also let `tag:hermes` reach that port (the example above only opens `tcp:443`). The reverse direction, a group chat run on the other machine with this Hermes's agents in it, doesn't work: this template doesn't expose Hermes's API server on your tailnet.

**How Hermes itself gets there.** A small router runs inside the hermes container on `127.0.0.1:1081`, and Hermes's processes get `HTTP_PROXY`/`HTTPS_PROXY` pointing at it (with `NO_PROXY` for `localhost` and `.railway.internal`). It sends your tailnet's names and 100.x IPs to the tailscale service and connects everything else directly itself, so your model provider and chat platforms don't depend on the tailscale service. HTTP(S) clients that honor `HTTP(S)_PROXY` (Hermes's group chats, `curl`, Python's urllib, httpx and requests) reach the tailnet this way.

This means **all of Hermes's outbound connections now pass through the local router** (public ones are connected directly by it). It is supervised: if it stops, it is restarted at once; if it can't start at all, Hermes boots without it, with direct connections, and the logs say so.

To opt out, set `TAILNET_ROUTE_HERMES=off` on the **hermes** service: the `tailnet` command keeps working, Hermes's own connections are left alone. Setting your own proxy variables (`HTTP_PROXY`, `HTTPS_PROXY` or `ALL_PROXY`) on the hermes service does the same: Hermes then uses yours. The logs say so at boot.

**4. Limitations**

- Use full names under your tailnet's domain or 100.x IPs. Short names are not supported: the Hermes container has no MagicDNS.
- TCP only: HTTP(S) through the proxy variables, `tailnet` and `ssh`. ICMP ping does not work; try a TCP or HTTP request instead. UDP is not wired up.
- Modest throughput (userspace networking): fine for APIs and SSH, not for bulk data.
- Clients that ignore the proxy variables don't reach the tailnet by themselves: aiohttp clients without `trust_env=True`, stdio MCP servers (the MCP SDK passes them only a short list of environment variables), and Node's `fetch` unless `NODE_USE_ENV_PROXY=1` is set. These reach the tailnet only through the `tailnet` command (or `tailnet env`, if they honor `ALL_PROXY`).

To turn it off, set `TAILNET_ACCESS=off` and redeploy both services. The command, the SSH settings, the skill and the proxy variables are removed.

| Variable | Service | Use |
|---|---|---|
| `TAILNET_ACCESS` | tailscale (hermes reads it) | `on` to reach your tailnet (default `off`) |
| `TAILNET_DOMAIN` | tailscale (hermes reads it) | Your tailnet's domain, e.g. `tail1234.ts.net`: only names under it go to your tailnet |
| `TAILNET_ROUTE_HERMES` | hermes | `off` keeps the `tailnet` command but leaves Hermes's own connections alone (default `on`) |

---

## Security

- **No public endpoint.** Hermes is reachable only on Railway's private network; the only way in from outside is the Tailscale machine on your tailnet.
- **Sign-in always on.** A non-loopback Webapp can't run without a sign-in provider.
- **No path into your tailnet by default; when enabled, limited by your Tailscale access rules.** With `TAILNET_ACCESS=off` there is no proxy, and nothing in either container can reach your other devices.
- **The optional proxy has no password.** Anything on the project's Railway private network can use it (ports 1055 and 1080). By default that is only this template's two services, so don't add services you don't trust to the same project environment. It listens on the private network address only, so devices on your tailnet can't use it.
- **The access rules are the only limit.** The proxy also reaches the public internet (which Hermes can already do directly). `tailnet`, the SSH settings and Hermes's local router send only your tailnet's names and Tailscale IPs through it, but that is routing, not protection: the agent has a terminal and can use the proxy directly.
- **The login link only appears in your Railway logs.** Whoever opens it first picks the Tailscale account, so don't share logs before signing in.
- **Tailscale state is root-only**, in its own container and volume, out of reach of the agent.
- **The agent can read its own sign-in variables** (it has a terminal). No Tailscale credential is ever on the hermes service.
- **Shared tailnet?** Restrict who can reach `hermes` in your [access controls](https://login.tailscale.com/admin/acls).

---

## Cost estimate

Hobby plan ($5/month including $5 of usage), billed per minute:

| Item | Monthly |
|---|---|
| hermes (0.4–1 GB RAM, light CPU) | $4–11 |
| tailscale (~50 MB RAM) | ~$0.70 |
| volumes + daily backups | $0.30–1.50 |
| **Total** | **≈ $5–13** |

LLM usage is billed by your provider.

---

## Upgrades

- **Checked daily.** New stable Hermes Agent and Tailscale releases are picked up automatically (no release candidates).
- **Tested first.** Each upgrade passes the full test suite (boot, sign-in, Desktop API, cron, end-to-end Tailscale, and an upgrade from the previous Hermes version that must keep its data) before it's published. Major Hermes versions are reviewed by hand.
- **You choose when.** Railway shows **update available** on your project; apply it when you like. See the [changelog](https://github.com/lludol/hermes-agent-tailscale-railway/blob/main/CHANGELOG.md).
- **Your data stays** on the volume; Hermes migrates its config on first boot.

### Backups

The **hermes** volume is backed up **daily**. Check **hermes → Backups** shows **Daily** and enable it if not. To roll back an upgrade, restore the backup from before it, then **Rollback** to the previous deployment.

---

## Troubleshooting

**Can't find the login link:** tailscale service → **Deployments** → latest → **View logs**, look for `ACTION NEEDED`. If the deployment failed (30-minute limit), **Redeploy**.

**Desktop "Test" fails / URL doesn't load:** your device must be on the same tailnet (`tailscale status` lists `hermes`), and the tailscale logs must show `Hermes is ready on your tailnet`. An **Enable HTTPS** box means HTTPS is still off: see step 3 of the setup.

**`could not connect to local backend server at 127.0.0.1:443: connection refused`** (tailscale logs): your device reaches the machine, but HTTPS is not being served yet. Enable HTTPS (step 3), then **Restart** the tailscale service.

**Same message with `127.0.0.1:80`:** something opened `http://`. Use `https://`.

**`[RATELIMIT]`** (tailscale logs): Tailscale is only muting repeated log lines. It is not a limit on your account or certificate; look at the message it repeats.

**`502 Bad Gateway`:** Hermes is still starting. Wait for the **hermes** service to turn green.

**Machine named `hermes-1`:** delete the old `hermes` machine in the [admin console](https://login.tailscale.com/admin/machines) and rename the new one.

**Stopped working after months:** the machine key expired. Restart the tailscale service, open the new link, then disable key expiry.

**"Invalid credentials":** copy the values again from the **hermes** Variables tab.

**`tailnet: proxy not reachable`:** `TAILNET_ACCESS` is not `on` on the tailscale service, or that service is not ready yet. Check its logs for `outbound tailnet access: on`.

**`tailnet: command not found`:** the **hermes** service doesn't have `TAILNET_ACCESS=on`. See [Reach your other devices](#reach-your-other-devices-optional), step 1, and redeploy **hermes**.

**`tailnet: cannot reach <device>`** (refused or timed out): your access rules don't allow `tag:hermes` to that port, or nothing listens on the device's tailnet interface (a service bound to `127.0.0.1` or to a LAN address only may not be reachable).

**A short name doesn't resolve:** use the full `<device>.<tailnet>.ts.net` name.

**`can't start new thread` or `Resource temporarily unavailable`:** the container ran out of its 1000 processes and threads. Railway shows it every processor of the host (often 48), and build tools start a thread for each. Set `HERMES_CPUS=16` on the **hermes** service and redeploy it: Hermes and all it starts then use only 16.

**Browser tool fails (Chromium exit -6):** expected on Railway for now, see the known limitation above.

**Image-size error on deploy:** use the Hobby plan or higher.

## License

[MIT](https://github.com/lludol/hermes-agent-tailscale-railway/blob/main/LICENSE). Hermes Agent and Tailscale, and their logos in `assets/services/`, belong to their respective owners. Not affiliated with Nous Research or Tailscale.
