# Changelog

Upstream upgrades are checked daily and tested automatically before they are published. When a new entry lands here, Railway shows an "update available" notice on your project.

## Upgrades

<!-- upgrades -->
- 2027-01-02: Hermes Agent v1.1.2 → v1.1.3 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.1.3))
- 2026-12-28: New optional variable `HERMES_CPUS` on the hermes service: how many processors Hermes and all it starts may use. It helps if builds use up the 1000 processes and threads of the container. Without it, nothing changes.
- 2026-12-28: Hermes Agent v1.1.1 → v1.1.2 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.1.2))
- 2026-12-25: Hermes Agent v1.1.0 → v1.1.1 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.1.1))
- 2026-12-24: Hermes Agent v1.0.8 → v1.1.0 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.1.0))
- 2026-12-20: Hermes Agent v1.0.7 → v1.0.8 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.8))
- 2026-12-19: With `TAILNET_ACCESS=on`, Hermes itself now reaches your tailnet too (group chats with agents on other machines, MCP servers, model endpoints), through a local router; public traffic still connects directly. Set the new `TAILNET_DOMAIN` (shown in the tailscale logs) to use names: only your own tailnet goes through Tailscale. See [Reach your other devices](https://github.com/lludol/hermes-agent-tailscale-railway#reach-your-other-devices-optional).
- 2026-12-18: Hermes Agent v1.0.6 → v1.0.7 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.7))
- 2026-12-17: Hermes Agent v1.0.5 → v1.0.6 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.6))
- 2026-12-16: Hermes Agent v1.0.4 → v1.0.5 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.5))
- 2026-12-16: Tailscale v1.106.5 → v1.106.6 ([release notes](https://github.com/tailscale/tailscale/releases/tag/v1.106.6))
- 2026-12-15: Optional outbound access from Hermes to your tailnet (`TAILNET_ACCESS=on`), off by default. See [Reach your other devices](https://github.com/lludol/hermes-agent-tailscale-railway#reach-your-other-devices-optional).
- 2026-12-15: Hermes Agent v1.0.3 → v1.0.4 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.4))
- 2026-12-13: Tailscale v1.106.4 → v1.106.5 ([release notes](https://github.com/tailscale/tailscale/releases/tag/v1.106.5))
- 2026-12-12: Hermes Agent v1.0.2 → v1.0.3 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.3))
- 2026-12-11: Hermes Agent v1.0.0 → v1.0.2 ([release notes](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.2))
- 2026-12-10: Initial release with Hermes Agent v1.0.0 and Tailscale v1.106.4.
