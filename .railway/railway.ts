// Railway Infrastructure as Code for hermes-agent-tailscale-railway.
//
// Two services from this one repository, connected over Railway private
// networking, with NO public domain on either:
//
//   hermes     Hermes Agent gateway + Webapp (/hermes, port 9120, volume /opt/data)
//   tailscale  Tailscale userspace node; `tailscale serve` exposes Hermes on
//              https://<TS_HOSTNAME>.<tailnet>.ts.net (/tailscale, volume /var/lib/tailscale)
//
// Mirrors the service settings of the published Railway template.

import { defineRailway, github, project, service, volume } from "railway/iac";

const REPO = "lludol/hermes-agent-tailscale-railway";
const BRANCH = "main";

const HERMES_WEBAPP_PORT = "9120";
const TAILSCALE_HEALTH_PORT = "9002";

export default defineRailway(() => {
  const hermesData = volume("hermes-data");
  const tailscaleState = volume("tailscale-state");

  const hermes = service("hermes", {
    source: github(REPO, { branch: BRANCH, rootDirectory: "/hermes" }),
    build: {
      builder: "DOCKERFILE",
      dockerfilePath: "Dockerfile",
      watchPatterns: ["/hermes/**"],
    },
    // Railway probes PORT from inside its network; no public domain needed.
    healthcheck: "/api/status",
    healthcheckTimeout: 300,
    deploy: {
      restartPolicyType: "ON_FAILURE",
      restartPolicyMaxRetries: 10,
    },
    // Daily backups: Hermes migrates its data forward on upgrades, so a backup
    // is the way back. Railway keeps them under the service's Backups tab.
    volumeMounts: {
      "/opt/data": { ...hermesData, backupSchedules: ["DAILY"] },
    },
    env: {
      // Webapp port (bound to "::" by the init script) and healthcheck port.
      PORT: {
        value: HERMES_WEBAPP_PORT,
        description: "Port the Hermes Webapp listens on. Also used by the Railway healthcheck.",
      },

      // Sign-in providers. Username/password for the browser and the Desktop
      // "Sign in" option; session token for the Desktop "Session token" option.
      HERMES_DASHBOARD_BASIC_AUTH_USERNAME: {
        value: "admin",
        description: 'Username to sign in from the browser or Hermes Desktop ("Sign in").',
      },
      HERMES_DASHBOARD_BASIC_AUTH_PASSWORD: {
        generator: "${{secret(32)}}",
        description: 'Password to sign in from the browser or Hermes Desktop ("Sign in").',
      },
      HERMES_DASHBOARD_BASIC_AUTH_SECRET: {
        generator: '${{secret(64, "abcdef0123456789")}}',
        isSealed: true,
        description: "Key that signs login sessions, keeping you signed in across restarts.",
      },
      HERMES_DASHBOARD_SESSION_TOKEN: {
        generator: '${{secret(64, "abcdef0123456789")}}',
        description: 'Token for Hermes Desktop\'s "Session token" connection option.',
      },
    },
  });

  const tailscale = service("tailscale", {
    source: github(REPO, { branch: BRANCH, rootDirectory: "/tailscale" }),
    build: {
      builder: "DOCKERFILE",
      dockerfilePath: "Dockerfile",
      watchPatterns: ["/tailscale/**"],
    },
    // /healthz turns 200 once the machine is signed in to Tailscale. On the
    // first deploy that waits for the user to open the login link in the logs.
    healthcheck: "/healthz",
    healthcheckTimeout: 1800,
    deploy: {
      restartPolicyType: "ON_FAILURE",
      restartPolicyMaxRetries: 10,
    },
    volumeMounts: {
      "/var/lib/tailscale": tailscaleState,
    },
    env: {
      PORT: {
        value: TAILSCALE_HEALTH_PORT,
        description: "Port of the Tailscale health endpoint (/healthz) used by the Railway healthcheck.",
      },
      HERMES_PORT: {
        value: HERMES_WEBAPP_PORT,
        description: "Port of the Hermes Webapp that Tailscale forwards traffic to.",
      },
      TS_HOSTNAME: {
        value: "hermes",
        description: "Tailscale machine name. Your URL is https://<TS_HOSTNAME>.<tailnet>.ts.net.",
      },
      HERMES_PRIVATE_HOST: hermes.env.RAILWAY_PRIVATE_DOMAIN,
      TAILNET_ACCESS: {
        value: "off",
        description:
          '"on" lets Hermes reach your other Tailscale machines, as far as your access rules allow. Redeploy both services after changing it.',
      },
      TAILNET_DOMAIN: {
        value: "",
        description:
          "Your tailnet's domain, e.g. tail1234.ts.net (shown in this service's logs when TAILNET_ACCESS is on). Only names under it go to your tailnet.",
      },
      // Template editor default: 30 minutes to open the login link (matches
      // TS_BOOT_TIMEOUT in tailscale/Dockerfile). Same value as healthcheckTimeout.
      RAILWAY_HEALTHCHECK_TIMEOUT_SEC: {
        value: "1800",
        description: "Time (30 min) to open the Tailscale login link in the logs before the deploy fails.",
      },
    },
  });

  // Outbound tailnet access (opt-in): hermes reads the switch, the proxy host
  // and the tailnet's domain from the tailscale service, so nobody types a
  // hostname. Added here because the two services reference each other.
  hermes.variables = {
    ...hermes.variables,
    TAILNET_ACCESS: tailscale.env.TAILNET_ACCESS,
    TAILNET_PROXY_HOST: tailscale.env.RAILWAY_PRIVATE_DOMAIN,
    TAILNET_DOMAIN: tailscale.env.TAILNET_DOMAIN,
  };

  return project("hermes-agent-tailscale-railway", {
    variables: {
      ignore: ["RAILWAY_*", "hermes/*_API_KEY"],
    },
    resources: [hermes, tailscale, hermesData, tailscaleState],
  });
});
