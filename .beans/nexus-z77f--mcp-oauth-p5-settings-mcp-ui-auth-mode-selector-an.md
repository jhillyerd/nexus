---
# nexus-z77f
title: 'MCP OAuth P5: Settings -> MCP UI (auth mode selector and Connect/Reconnect/Disconnect)'
status: completed
type: task
priority: normal
created_at: 2026-12-14T20:57:53Z
updated_at: 2026-12-17T20:24:50Z
parent: nexus-pt1s
blocked_by:
    - nexus-mktn
---

Implement Phase 5 of docs/plans/mcp-oauth.md:

- [x] Add HTTP auth mode selector (Static headers vs OAuth 2.1) to the Add/Edit MCP server dialog in src/nexus/ui/settings.gleam
- [x] Add collapsible Advanced section for optional manual Client ID, Client Secret, and Scopes overrides in OAuth mode
- [x] Render NeedsAuth badge + Connect/Reconnect link (top-level navigation to /mcp/<name>/oauth/start) + Disconnect button and masked connection/expiry status on MCP server cards
- [x] Add offline UI test coverage in test/ui_test.gleam (mode switching, NeedsAuth rendering, Connect/Disconnect flows, no secret leakage)

- [x] Wire `/?settings=mcp` query param into page shell / WebSocket flags / `ui.init` so returning from `/mcp/oauth/callback` opens Settings -> MCP directly (from P4 CodeRabbit review)

## Summary of Changes

- Added HTTP authentication mode selector (`Static headers` vs `OAuth 2.1`) and collapsible `<details>` Advanced manual client override fields (`Client ID`, `Client Secret`, `Scopes`, plus `Clear saved client secret` on edit) to Add/Edit MCP server dialogs in `src/nexus/ui/settings.gleam`.
- Added OAuth badge, masked connection/expiry/client-id status line, top-level Connect/Reconnect `<a href="/mcp/<name>/oauth/start">` link, and Disconnect action (`mcp_registry.disconnect_oauth`) on MCP server cards.
- Wired `/?settings=<tab>` (including `/?settings=mcp`) through `src/nexus/ui/page.gleam` (`thread_js`), `src/nexus/ui/runtime.gleam`, and `src/nexus/ui.gleam` (`Flags.settings_tab`) with admin role gating.
- Added offline UI test coverage in `test/ui_test.gleam` (`settings_mcp_oauth_ui_flows_and_no_secret_leak_test`).
