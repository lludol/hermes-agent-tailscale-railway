# PLAN: hermes-agent-tailscale-railway

Status: **approved and built** (2026-12-10). `scripts/test-local.sh` passes 32 checks.

Scope: Hermes Desktop (official app) and the browser Webapp, over Tailscale only. The
mobile app is out of scope for now. Automatic upgrades come in a later task.

## 1. Architecture

```
Desktop / browser ──HTTPS (tailnet only)──▶ https://<TS_HOSTNAME>.<tailnet>.ts.net
                                              │  tailscale serve (ts.net certificate)
                                              ▼
            ┌────────────── Railway project / environment (private network) ─────────────┐
            │  tailscale                                 hermes                            │
            │  tailscale/tailscale, containerboot  ─HTTP─▶ nousresearch/hermes-agent        │
            │  userspace networking                      gateway + Webapp on [::]:9120     │
            │  volume /var/lib/tailscale (0700 root)     volume /opt/data                  │
            │  TS_AUTHKEY lives here only                s6-overlay supervision kept       │
            └──────────────────────────────────────────────────────────────────────────────┘
            (no public domain on either service)
```

### hermes (`/hermes`)
- `FROM nousresearch/hermes-agent:${HERMES_VERSION}@${HERMES_DIGEST}`. The image's
  ENTRYPOINT (`entrypoint-dispatch.sh` running s6-overlay `/init`) is unchanged.
- `railway-webapp-init.sh` writes the whole `webapp` section of `config.yaml` on every
  boot: `{enabled: true, host: "::", port: $PORT|9120, public_url: ""}`. The Webapp has
  no environment overrides. The script runs:
  - as cont-init `016-railway-webapp`: after bootstrap and config migrations, before
    profile reconcile, as root, dropping to `hermes`;
  - from the CMD `start.sh`, when the entrypoint is not PID 1 and cont-init is skipped.
    A marker in `/run` prevents a double run.
- `start.sh` then runs `exec hermes gateway run`, which starts the gateway, the cron
  scheduler and the Webapp listener. No messaging platforms are configured.
- Sign-in: the bundled providers read their variables straight from the environment.
  - `basic` (username/password): for the browser and Desktop's **Sign in** option.
  - `session-token`: for Desktop's **Session token** option.
  - A `::` bind always engages the sign-in gate, which fails closed without a provider.

### tailscale (`/tailscale`)
- `FROM tailscale/tailscale:${TS_VERSION}@${TS_DIGEST}`. `entrypoint.sh` does the
  following, then `exec`s the image's `containerboot`:
  - validates the variables;
  - makes the state directory root-only (`0700 root`);
  - refuses to start with neither a key nor existing node state;
  - writes the serve config: `${TS_CERT_DOMAIN}:443` → `http://$HERMES_PRIVATE_HOST:$HERMES_PORT`.
- containerboot settings, set as ENV in the Dockerfile:
  - `TS_USERSPACE=true` (there is no TUN device on Railway)
  - `TS_AUTH_ONCE=true`, so the auth key is used only once
  - `TS_STATE_DIR=/var/lib/tailscale`
  - `TS_ACCEPT_DNS=false`
  - `TS_ENABLE_HEALTH_CHECK=true`, serving `/healthz` on `[::]:9002` for the Railway
    healthcheck
- `tailscale serve` accepts a non-localhost `http://` target. In userspace mode it dials
  the target with the system dialer, so Railway's private DNS works. I checked this in
  the v1.106.4 source.

### Host header and auth, end to end
- `tailscale serve` keeps the incoming `Host` and adds `X-Forwarded-Proto/-Host/-For`.
- On a wildcard bind (`::`), Hermes' Host guard accepts any Host. The listener is
  reachable only over the Railway private network.
- `webapp.public_url` is not set: it is needed only for OAuth. Trusted proxies are not
  set either. As a result:
  - session cookies lack the `Secure` flag, but they only travel inside Tailscale's HTTPS;
  - the login rate limit (10/min) is shared by all clients.

## 2. Exact versions

| Component | Pin |
|---|---|
| Hermes Agent | `nousresearch/hermes-agent:v1.0.0@sha256:0e964bd756f03328d591d12e5457259fdc494f014defc800dfe36798f9d392a8` (latest stable GitHub release; the same digest is on `stable` and `latest`) |
| Tailscale | `tailscale/tailscale:v1.106.4@sha256:f35eb2bb8142b452a8f3bd04b163406200c3a28cb11437b539efdec9bad23a9c` (latest stable GitHub release; Docker's `stable` tag still points to v1.104.7) |
| s6-overlay | 3.2.3.0 (inherited from the Hermes image) |
| Railway IaC SDK | `railway@3.21.0` (npm, dev dependency); Railway CLI ≥ 5.42.1 |

## 3. Decisions (conflicts between the docs and the brief, all resolved)

1. **No `railway.toml`.** Railway's Config-as-Code is deprecated: new services cannot use
   it, and existing files stop being read on 2027-01-01. The repo ships
   `.railway/railway.ts` (IaC) instead. The template is configured in the template
   composer, and the README lists the settings.
2. **No s6 files for Tailscale.** The tailscale container runs the standard Tailscale
   image, whose containerboot supervises tailscaled. Hermes gets one cont-init script.
3. **No `hermes gateway migrate --backends`.** It exits 6 inside containers, and a fresh
   deploy has nothing to migrate. The gateway serves `/api/status`, `/api/ws` and
   `/api/pty` itself, so the `HERMES_DASHBOARD=1` fallback is not needed.
4. **Port 9120**, the default for the gateway Webapp. Desktop and browsers use the
   ts.net URL on port 443.
5. **README headers** follow the brief exactly ("on Railway", H2 "Why Deploy").
6. **Hobby plan required.** The image is about 4.7 GB, over the Free and Trial 4 GB
   image limit.
7. **Minimal configuration** (decided after the first build). Removed:
   - `TS_TAILNET_DOMAIN` / `HERMES_PUBLIC_URL` (needed only for OAuth)
   - trusted-proxy auto-detection
   - `TS_SSH` (`railway ssh` covers both containers)
   - `HERMES_WEBAPP_PORT`

   Kept: username/password, the session token, and both healthchecks.
8. **App settings live in Hermes, not in Railway variables.** That covers model provider
   keys, the model, the timezone and platforms. Users set them from Desktop, the Desktop
   terminal, or by asking the agent. They persist in `/opt/data`.

## 4. Variables

| Service | Variable | Value |
|---|---|---|
| tailscale | `TS_AUTHKEY` | **user input**: a tagged, pre-authorized, single-use key, deleted after the first boot |
| tailscale | `TS_HOSTNAME` | `hermes` |
| tailscale | `HERMES_PRIVATE_HOST` | `${{hermes.RAILWAY_PRIVATE_DOMAIN}}` |
| tailscale | `HERMES_PORT` | `9120` |
| tailscale | `PORT` | `9002` (healthcheck `/healthz`) |
| hermes | `PORT` | `9120` (Webapp port, healthcheck `/api/status`) |
| hermes | `HERMES_DASHBOARD_BASIC_AUTH_USERNAME` | `admin` |
| hermes | `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` | `${{secret(32)}}` |
| hermes | `HERMES_DASHBOARD_BASIC_AUTH_SECRET` | `${{secret(64, "abcdef0123456789")}}` (sealed) |
| hermes | `HERMES_DASHBOARD_SESSION_TOKEN` | `${{secret(64, "abcdef0123456789")}}` |

## 5. Security
- No secrets in the repo.
- `TS_AUTHKEY` is set only on the tailscale service. The README recommends a tagged,
  pre-authorized, single-use key and an access rule where only the owner reaches
  `tag:hermes:443` and the tag has no outbound grants.
- The Tailscale state is in another container and volume (`0700 root`), so the `hermes`
  user (UID 10000) and the agent cannot read it.
- Known and documented: the agent can read its own sign-in variables. This crosses no
  trust boundary.

## 6. Files
```
hermes/Dockerfile               FROM pinned image (ARGs at top) + 3 scripts, CMD start.sh
hermes/railway-webapp-init.sh   writes the webapp section of config.yaml (idempotent)
hermes/cont-init.sh             -> /etc/cont-init.d/016-railway-webapp
hermes/start.sh                 init if needed (non-PID-1 path), exec `hermes gateway run`
tailscale/Dockerfile            FROM pinned image (ARGs at top), containerboot defaults as ENV
tailscale/entrypoint.sh         validates env, chmod 700 state, renders serve.json, execs containerboot
.railway/railway.ts             IaC for both services (typechecked: `npm run check:iac`)
package.json, package-lock.json railway SDK + typescript (dev)
scripts/test-local.sh           local smoke test (+ real-tailnet test when TS_AUTHKEY is set)
README.md  LICENSE  .env.example  .gitignore  PLAN.md
```

## 7. Verified locally
- `scripts/test-local.sh`: 32 checks.
  - Boot under s6, the init script ran, `webapp.host = ::`, `config.yaml` owned by `hermes`.
  - Sign-in gate on, with `basic` + `session-token`.
  - The Webapp redirects to `/login`.
  - Session token in the header and as Bearer.
  - Browser cookie sign-in, and the Webapp loads.
  - Desktop native sign-in: authorize, `/login`, a loopback code, the token exchange,
    then a Bearer token that opens `/api/ws` (101).
  - `/api/ws` and `/api/pty` refuse requests without credentials.
  - The ts.net Host and `healthcheck.railway.app` Host are accepted.
  - The cron scheduler runs.
  - The tailscale image refuses to start with no key and no state.
- By hand: a second boot on the same volume, the non-PID-1 path (`docker run --init`),
  and shellcheck (clean).

## 8. Open questions (need Railway / a real tailnet / Desktop)
1. **Real tailnet test.** Run `TS_AUTHKEY=<ephemeral tagged key> scripts/test-local.sh`
   to check that `tailscale serve` comes up, the state directory permissions, and HTTPS
   through ts.net.
2. **Desktop end to end** through `https://<host>.<tailnet>.ts.net`, in both auth modes,
   plus the terminal (`/api/pty`) and file attach (large WebSocket frames through
   `tailscale serve`).
3. **Railway healthchecks without a public domain**: `/api/status` on 9120 and
   `/healthz` on 9002.
4. **PID 1 on Railway.** The logs should show `s6-rc: info: service ... started`, not the
   "not PID 1" warning. Both paths work.
5. **`.railway/railway.ts` against a real project** (`railway config plan`): watch paths
   relative to the repo root, the generated-secret syntax, and the reference
   `${{hermes.RAILWAY_PRIVATE_DOMAIN}}`.
6. **The first HTTPS request** waits for the ts.net certificate. The tailnet needs
   MagicDNS + HTTPS Certificates enabled.
7. **The Desktop model-provider setup** on a remote backend (the README leads with it).
