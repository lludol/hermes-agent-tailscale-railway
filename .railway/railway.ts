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
      PORT: HERMES_WEBAPP_PORT,

      // Sign-in providers. Username/password for the browser and the Desktop
      // "Sign in" option; session token for the Desktop "Session token" option.
      HERMES_DASHBOARD_BASIC_AUTH_USERNAME: "admin",
      HERMES_DASHBOARD_BASIC_AUTH_PASSWORD: {
        generator: "${{secret(32)}}",
        description: "Webapp / Desktop sign-in password (username: HERMES_DASHBOARD_BASIC_AUTH_USERNAME)",
      },
      HERMES_DASHBOARD_BASIC_AUTH_SECRET: {
        generator: '${{secret(64, "abcdef0123456789")}}',
        isSealed: true,
        description: "Session signing key; keeps sign-ins valid across restarts",
      },
      HERMES_DASHBOARD_SESSION_TOKEN: {
        generator: '${{secret(64, "abcdef0123456789")}}',
        description: "Paste into Hermes Desktop > Remote machine > Session token",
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
      PORT: TAILSCALE_HEALTH_PORT,
      TS_HOSTNAME: "hermes",
      HERMES_PRIVATE_HOST: hermes.env.RAILWAY_PRIVATE_DOMAIN,
      HERMES_PORT: HERMES_WEBAPP_PORT,
    },
  });

  return project("hermes-agent-tailscale-railway", {
    variables: {
      ignore: ["RAILWAY_*", "hermes/*_API_KEY"],
    },
    resources: [hermes, tailscale, hermesData, tailscaleState],
  });
});
