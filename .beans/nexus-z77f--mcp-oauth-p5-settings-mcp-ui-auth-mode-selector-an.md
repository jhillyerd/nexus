---
# nexus-z77f
title: 'MCP OAuth P5: Settings -> MCP UI (auth mode selector and Connect/Reconnect/Disconnect)'
status: todo
type: task
priority: normal
created_at: 2026-12-14T20:57:53Z
updated_at: 2026-12-17T18:07:55Z
parent: nexus-pt1s
blocked_by:
    - nexus-mktn
---

Implement Phase 5 of docs/plans/mcp-oauth.md:

- [ ] Add HTTP auth mode selector (Static headers vs OAuth 2.1) to the Add/Edit MCP server dialog in src/nexus/ui/settings.gleam
- [ ] Add collapsible Advanced section for optional manual Client ID, Client Secret, and Scopes overrides in OAuth mode
- [ ] Render NeedsAuth badge + Connect/Reconnect link (top-level navigation to /mcp/<name>/oauth/start) + Disconnect button and masked connection/expiry status on MCP server cards
- [ ] Add offline UI test coverage in test/ui_test.gleam (mode switching, NeedsAuth rendering, Connect/Disconnect flows, no secret leakage)

- [ ] Wire `/?settings=mcp` query param into page shell / WebSocket flags / `ui.init` so returning from `/mcp/oauth/callback` opens Settings -> MCP directly (from P4 CodeRabbit review)
