# Deploy and Host Hermes Agent (Private via Tailscale) on Railway

[Hermes Agent](https://github.com/NousResearch/hermes-agent) is the open-source, self-improving AI agent from Nous Research: it has persistent memory, skills, a terminal, a browser, and scheduled (cron) jobs. This template runs your own Hermes on Railway, reachable **only from your Tailscale tailnet**, from the **Hermes Desktop** app or a browser. It has no public URL.

## About Hosting Hermes Agent (Private via Tailscale)

Hermes runs as a long-lived **gateway**. The gateway owns your chats, memory, cron scheduler and the **Webapp** API that Hermes Desktop connects to (`/api/status`, `/api/ws`, `/api/pty`). This template deploys two Railway services from one repository:

- **hermes** runs the official `nousresearch/hermes-agent` image, pinned by digest, with its data on a volume.
- **tailscale** runs a Tailscale node that serves `https://hermes.<your-tailnet>.ts.net` with a valid certificate and proxies to Hermes over Railway's private network.

Neither service has a public domain. Sign-in stays on (username/password or session token), and the only way in is through your tailnet.

## Common Use Cases

- A personal, always-on AI agent that you drive from Hermes Desktop on any of your machines
- Scheduled jobs (cron) that keep running while your laptop is closed
- A remote coding and research workspace with a terminal, files and a browser, in the cloud
- A private agent for a small trusted team that shares one tailnet, with no public attack surface

## Dependencies for Hermes Agent (Private via Tailscale) Hosting

- [Hermes Agent](https://github.com/NousResearch/hermes-agent) `v1.0.0` (Docker image `nousresearch/hermes-agent`, pinned by digest)
- [Tailscale](https://tailscale.com) `v1.106.4` (Docker image `tailscale/tailscale`, pinned by digest), userspace networking + `tailscale serve`
- An LLM provider account (Nous Portal, OpenRouter, Anthropic, OpenAI, …)
- [Hermes Desktop](https://hermesagent.com/docs/user-guide/desktop) on your computer

### Deployment Dependencies

- A Tailscale account: [tailscale.com](https://tailscale.com). The free Personal plan is enough.
- In your tailnet, enable MagicDNS and HTTPS Certificates: [Tailscale admin → DNS](https://login.tailscale.com/admin/dns)
- A tagged, pre-authorized auth key: [Tailscale admin → Settings → Keys](https://login.tailscale.com/admin/settings/keys)
- Hermes Desktop: [hermesagent.com/docs/user-guide/desktop](https://hermesagent.com/docs/user-guide/desktop)
- Hermes docs, remote backends: [Connecting to a remote backend](https://hermesagent.com/docs/user-guide/desktop#connecting-to-a-remote-backend) and [Webapp Authentication](https://hermesagent.com/docs/user-guide/features/webapp-auth)
- A Railway **Hobby plan or higher**. The Hermes image is about 4.7 GB, which is over the Free and Trial plans' 4 GB image limit.

### Implementation Details

```
Hermes Desktop ──HTTPS (tailnet only)──▶ https://hermes.<tailnet>.ts.net
                                            │  tailscale serve (ts.net certificate)
                                            ▼
            ┌────────────── Railway project (private network) ──────────────┐
            │  tailscale                         hermes                       │
            │  userspace tailscaled  ──HTTP──▶  gateway + Webapp on [::]:9120 │
            │  volume /var/lib/tailscale         volume /opt/data             │
            └─────────────────────────────────────────────────────────────────┘
```

- **hermes** (`/hermes`) is `FROM nousresearch/hermes-agent:<tag>@<digest>`. It keeps the image's entrypoint and its s6-overlay supervision. On every boot, an init step writes the `webapp` section (`enabled: true`, `host: "::"`, `port: 9120`) into `/opt/data/config.yaml`, because the Webapp is configured only through `config.yaml`. Sign-in comes from the `HERMES_DASHBOARD_*` variables, which Hermes reads directly. The container then runs `hermes gateway run`, which brings up the gateway, the cron scheduler and the Webapp.
- **tailscale** (`/tailscale`) is `FROM tailscale/tailscale:<tag>@<digest>`. A small entrypoint writes the `tailscale serve` config (HTTPS 443 → `http://${{hermes.RAILWAY_PRIVATE_DOMAIN}}:9120`) and then starts the image's `containerboot` with:
  - `TS_USERSPACE=true`, because Railway has no TUN device
  - `TS_AUTH_ONCE=true`, so the node identity persists on the volume and the auth key is needed only once
- The `::` bind accepts both IPv4 and IPv6, so it works in new (dual-stack) and legacy (IPv6-only) Railway environments.

## Why Deploy Hermes Agent (Private via Tailscale) on Railway?

Railway is a singular platform to deploy your infrastructure stack. Railway will host your infrastructure so you don't have to deal with configuration, while allowing you to vertically and horizontally scale it.

By deploying Hermes Agent (Private via Tailscale) on Railway, you are one step closer to supporting a complete full-stack application with minimal burden. Host your servers, databases, AI agents, and more on Railway.

---

## Setup in 3 steps

### 1. Create a Tailscale auth key

1. In [Tailscale admin → DNS](https://login.tailscale.com/admin/dns), turn on **MagicDNS** and **HTTPS Certificates**. Note your **tailnet DNS name**, for example `tail1234.ts.net`. Your Hermes URL will be `https://hermes.tail1234.ts.net`.
2. In the [access controls](https://login.tailscale.com/admin/acls), declare the tag and restrict who can reach it. See [Tailnet policy](#tailnet-policy-acl) below.
3. In [Settings → Keys](https://login.tailscale.com/admin/settings/keys), click **Generate auth key** and choose:
   - **Reusable**: off (single-use)
   - **Ephemeral**: off. The node must survive restarts, and its state lives on the volume.
   - **Pre-approved**: on
   - **Tags**: `tag:hermes`

   Tagged nodes do not expire, so the node keeps working after the key is gone.

### 2. Deploy on Railway

Deploy the template and paste the key from step 1 into `TS_AUTHKEY` on the **tailscale** service. Every other variable has a default or is generated.

Wait for both services to turn green. This takes 3–5 minutes the first time, because the Hermes image is large. The tailscale logs show:

```
[hermes-ts] serve: https://hermes.<tailnet>.ts.net -> http://hermes.railway.internal:9120
```

After the first successful boot, delete the auth key in the Tailscale admin console and remove `TS_AUTHKEY` from Railway. The node identity is stored on the `tailscale` volume.

### 3. Connect Hermes Desktop (or a browser)

1. Make sure the computer running Desktop is on your tailnet.
2. In Hermes Desktop, open **Settings → Machines → Saved connections → Add connection → Remote machine**, and set:
   - **Name**: e.g. `Railway`
   - **Gateway URL**: `https://hermes.<tailnet>.ts.net`
   - **Authentication**: one of these:
     - **Session token**: paste the value of `HERMES_DASHBOARD_SESSION_TOKEN` from the Railway **hermes** service variables.
     - **Sign in**: Desktop opens the backend's `/login` page. Use `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` (default `admin`) and `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`.
3. Click **Test**. It checks both the HTTP and WebSocket legs. Then click **Save connection**.

**From a browser:** on a device on your tailnet, open `https://hermes.<tailnet>.ts.net` and sign in with the same username and password.

The first HTTPS request can take up to a minute while Tailscale issues the `ts.net` certificate.

**Model provider.** Once connected, pick a provider and model in Desktop's settings, or run `hermes setup` through the Desktop terminal. Alternatively, set a key such as `OPENROUTER_API_KEY` or `ANTHROPIC_API_KEY` as a variable on the **hermes** service, then redeploy.

---

## Railway variables

| Service | Variable | Default | Required | Description |
|---|---|---|---|---|
| tailscale | `TS_AUTHKEY` | – | first boot | Tagged, pre-authorized, single-use auth key. **Only on this service**, never on hermes. Delete it after the first boot. |
| tailscale | `TS_HOSTNAME` | `hermes` | – | MagicDNS name of the node. The URL becomes `https://<TS_HOSTNAME>.<tailnet>.ts.net`. |
| tailscale | `HERMES_PRIVATE_HOST` | `${{hermes.RAILWAY_PRIVATE_DOMAIN}}` | yes | Hermes' private hostname (Railway reference variable). |
| tailscale | `HERMES_PORT` | `9120` | yes | Hermes Webapp port. |
| tailscale | `PORT` | `9002` | – | Port of the `/healthz` endpoint, used for the Railway healthcheck. |
| hermes | `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | `admin` | yes* | Username for the browser and Desktop's **Sign in**. |
| hermes | `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | generated | yes* | Password for the browser and Desktop's **Sign in**. |
| hermes | `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | generated | yes* | Session signing key. Keeps sign-ins valid across restarts. |
| hermes | `HERMES_DASHBOARD_SESSION_TOKEN` | generated | yes* | Token for Desktop's **Session token** option. |
| hermes | `PORT` | `9120` | – | Webapp port, also probed by the Railway healthcheck. |
| hermes | `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, … | – | – | Optional. Usually you set the provider from Desktop instead (see below). |

\* At least one sign-in provider is required. Without one, Hermes refuses to serve the Webapp (fail closed). The template sets both.

`.env.example` lists the same variables with placeholder values.

**Everything else is configured from Hermes itself, not with Railway variables.** That covers model provider keys, the model, the timezone for cron, messaging platforms and skills. Use Desktop's settings, the Desktop terminal (`hermes setup`, `hermes config set …`), or just ask the agent. These settings live in `/opt/data` (`config.yaml`, `.env`), so they survive redeploys and image upgrades. Railway variables give no extra protection here, because the agent can read both its environment and its `.env`.

### Template composer settings

Railway's Config-as-Code files (`railway.toml` / `railway.json`) are deprecated, and new services cannot use them. This repository instead ships [`.railway/railway.ts`](.railway/railway.ts) (Railway Infrastructure as Code) for CLI deploys. The marketplace template uses the same settings in the template composer:

| Setting | hermes | tailscale |
|---|---|---|
| Source | this repo | this repo |
| Root directory | `/hermes` | `/tailscale` |
| Builder | Dockerfile | Dockerfile |
| Watch paths | `/hermes/**` | `/tailscale/**` |
| Volume | `/opt/data` | `/var/lib/tailscale` |
| Healthcheck path | `/api/status` (port `PORT=9120`) | `/healthz` (port `PORT=9002`) |
| Restart policy | On failure, 10 retries | On failure, 10 retries |
| Public networking | **none** | **none** |

To deploy from the CLI without the template:

```bash
# in your fork, after editing REPO in .railway/railway.ts
npm install
railway link
railway config plan
railway config apply
railway variables --service tailscale --set TS_AUTHKEY=tskey-auth-...
```

---

## Security

- **No public endpoint.** Neither service has a Railway domain. Hermes is reachable only on Railway's private network, and the only thing on that network is the tailscale proxy. Desktop reaches it through your tailnet.
- **Auth stays on.** The Webapp binds a non-loopback address (`::`), which always engages Hermes' sign-in gate. Hermes treats username/password as fine only on a trusted network or behind a VPN, which is what Tailscale provides here.
- **The agent can read its own environment.** Hermes has a terminal tool and can read environment variables, so it can see its own password and session token. This crosses no trust boundary, because the agent already controls its own home. For the same reason, `TS_AUTHKEY` is **set only on the tailscale service**, which is a separate container the agent cannot read.
- **Use a tagged, pre-authorized, single-use key, and delete it after the first boot.** The node state persists on the `tailscale` volume (`TS_AUTH_ONCE=true`), so the key is never needed again. If the key leaks before you delete it, it can add at most one node, and only with `tag:hermes`, which your policy keeps isolated.
- **Tailscale state is root-only** (`0700 root`, in the tailscale container and volume), out of reach of the `hermes` user (UID 10000) and the agent.
- **Host header.** A wildcard bind disables Hermes' application-level DNS-rebinding check. This is acceptable here because the listener is not reachable from any browser except through `tailscale serve`, on your tailnet.
- **Shell access** for maintenance goes through `railway ssh --service hermes` or `railway ssh --service tailscale`. Tailscale SSH is not enabled.

### Tailnet policy (ACL)

Add the tag and allow only your own user to reach the node. The node itself gets no outbound access. If your policy still contains the default "allow everything" rule, remove it, or the restriction below has no effect.

```jsonc
{
  "tagOwners": {
    "tag:hermes": ["autogroup:admin"]
  },
  "grants": [
    // Only you can open https://hermes.<tailnet>.ts.net
    { "src": ["you@example.com"], "dst": ["tag:hermes"], "ip": ["tcp:443"] }
    // No rule has tag:hermes as "src": the node cannot reach your other devices.
  ]
}
```

---

## Cost estimate

On the Hobby plan ($5/month, which includes $5 of usage), billed per minute:

| Item | Typical usage | Approximate monthly cost |
|---|---|---|
| hermes memory | 0.4–1 GB (more while browser tools run) | $4–10 |
| hermes CPU | ~0.02–0.05 vCPU average | $0.40–1 |
| tailscale | ~50 MB RAM, ~0.01 vCPU | ~$0.70 |
| volumes | 1–5 GB + 0.1 GB at $0.15/GB | $0.15–0.75 |
| **Total** | | **≈ $5–12 / month** |

LLM usage is billed separately by your provider. Builds and image storage are free on Railway.

---

## Upgrades

TODO: tested automatic upgrades on every Hermes release are coming in a separate change.

For now, to upgrade by hand, bump `HERMES_VERSION` and `HERMES_DIGEST` at the top of `hermes/Dockerfile` (or `TS_VERSION` / `TS_DIGEST` in `tailscale/Dockerfile`), run `scripts/test-local.sh`, and push. Hermes runs its own config migrations at boot.

---

## Troubleshooting

**The Desktop "Test" fails, or the URL does not load**
- Make sure the computer running Desktop is on the tailnet: `tailscale status` should list `hermes`.
- Check that your tailnet policy lets your user reach `tag:hermes` on `tcp:443`.
- Check that HTTPS Certificates are enabled in the DNS settings. The first request can take up to a minute while the certificate is issued.
- `curl https://hermes.<tailnet>.ts.net/api/status` should return JSON with `"auth_required": true`.

**tailscale logs `no node state ... and no TS_AUTHKEY`**
The volume is empty, for example on the first deploy or after the volume was replaced. Generate a new single-use key, set `TS_AUTHKEY`, and redeploy.

**The node shows up as `hermes-1`**
An older `hermes` machine still exists in your tailnet, for example from a lost volume. Delete the old machine in the admin console, then rename the new one, or set `TS_HOSTNAME`.

**`502 Bad Gateway` from `tailscale serve`**
Hermes is not up yet, because the first boot takes a few minutes. It can also mean `HERMES_PRIVATE_HOST` / `HERMES_PORT` are wrong. They should be `${{hermes.RAILWAY_PRIVATE_DOMAIN}}` and `9120`.

**hermes logs `no sign-in provider`, or `/api/status` works but the Webapp is off**
Make sure the `HERMES_DASHBOARD_*` variables exist on the hermes service. Then run `railway ssh --service hermes` and `hermes webapp --status`, which prints the reason.

**Signed out after every restart**
Set `HERMES_DASHBOARD_BASIC_AUTH_SECRET` to a stable value. The template generates one.

**Deploy fails with an image-size error**
The Hermes image is about 4.7 GB. Use the Hobby plan or higher.

**The logs show `container entrypoint is not PID 1`**
Hermes still works: the init script runs from the start command instead. Only the s6 auto-restart of a crashed gateway is lost, and Railway's restart policy covers that.

---

## Local testing

```bash
scripts/test-local.sh
```

The script builds the hermes image and boots it without Tailscale on `127.0.0.1:19120`. It waits for `/api/status`, then checks:
- the Webapp
- the sign-in gate
- the session token
- browser sign-in (cookie session)
- Desktop's **Sign in** flow (PKCE code exchange to a bearer token that opens `/api/ws`)
- `/api/ws` and `/api/pty`
- the `ts.net` Host header
- the cron scheduler

It exits non-zero on any failure. With `TS_AUTHKEY` exported (use an **ephemeral** tagged key for tests), it also boots the tailscale service on a shared Docker network and checks that `tailscale serve` comes up.

## License

[MIT](LICENSE). Hermes Agent and Tailscale are the property of their respective owners. This template is not affiliated with Nous Research or Tailscale.
