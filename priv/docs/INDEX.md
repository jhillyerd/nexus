# Nexus Self-Knowledge Index

Use `read_skill("nexus", "<topic>.md")` to load a specific guide. Load only the topic you need.

## Topics

- [bots.md](bots.md) — Providers, bot templates, per-thread frozen snapshots, toolsets, and chat-only bots.
- [skills.md](skills.md) — Postgres and built-in skills (`read_skill`), bot assignment, bundled files, read-only script staging, and `SKILL.md` import/export.
- [channels.md](channels.md) — Inter-bot DM channels (`bot_message`, `list_bots`), `allow_inbound`, hop limits, and archive/delete cascades.
- [projects.md](projects.md) — Shared project workspaces (`projects/<slug>`), project briefs, plugin data partitioning, and archiving.
- [workspaces.md](workspaces.md) — Local workspace tools (`bash`, `read_file`, `write_file`, `list_dir`), `thread` vs `bot` modes, `bwrap`/`nono` sandboxing, and network policies.
- [remote-nodes.md](remote-nodes.md) — Pairing remote hosts via `nexus-tui` (`/node/ws`), `env` vs `viewer` roles, and `target` routing.
- [plugins-mcp.md](plugins-mcp.md) — Compiled-in plugins (`searxng`, `exa`, `example`), stdio and Streamable HTTP MCP servers, OAuth 2.1, and Settings toggles.
- [compaction.md](compaction.md) — Context-window tracking, manual `/compact`, post-turn auto-compaction, overflow recovery, and KV-cache behavior.
- [configuration.md](configuration.md) — Operator environment variables, Postgres vs `DATABASE_URL`, first-run `/setup`, roles/API keys, and common footguns.
