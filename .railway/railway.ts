// Railway Infrastructure as Code for hermes-agent-tailscale-railway.
//
// Two services from this one repository, connected over Railway private
// networking, with NO public domain on either:
//
//   hermes     Hermes Agent gateway + Webapp (/hermes, port 9120, volume /opt/data)
//   tailscale  Tailscale userspace node; `tailscale serve` exposes Hermes on
//              https://<TS_HOSTNAME>.<tailnet>.ts.net (/tailscale, volume /var/lib/tailscale)
//
// Usage (Railway CLI >= 5.42.1, Node.js >= 22):
//   npm install                # TypeScript SDK used to evaluate this file
//   railway link               # pick the project + environment
//   railway config plan        # review
//   railway config apply
//
// Then set the one value only you have (left alone by this file, see `ignore`):
//   railway variables --service tailscale --set TS_AUTHKEY=tskey-auth-...
//
// The marketplace template is built in Railway's template composer with the
// same settings; see the README.

import { defineRailway, github, project, service, volume } from "railway/iac";

// Source repository (change it in your fork).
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
    volumeMounts: {
      "/opt/data": hermesData,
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
    healthcheck: "/healthz",
    healthcheckTimeout: 300,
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
      // Values only you have. Set them with `railway variables`; IaC leaves
      // them alone. TS_AUTHKEY lives on the tailscale service only. Model
      // provider keys are optional: Hermes Desktop can store them in
      // /opt/data/.env instead.
      ignore: [
        "RAILWAY_*",
        "tailscale/TS_AUTHKEY",
        "hermes/*_API_KEY",
      ],
    },
    resources: [hermes, tailscale, hermesData, tailscaleState],
  });
});
