---
# nexus-nw45
title: 'MCP HTTP P5: live-server e2e integration tests and documentation'
status: completed
type: task
priority: normal
created_at: 2026-12-13T18:51:03Z
updated_at: 2026-12-14T01:05:55Z
parent: nexus-mvo7
blocked_by:
    - nexus-w0vv
---

Add live-server end-to-end test coverage for MCP Streamable HTTP transport and update repo docs (see #258).

- [x] Add a local mock HTTP MCP server fixture in `e2e/` supporting `initialize` (with `Mcp-Session-Id`), `notifications/initialized`, `tools/list`, `tools/call` (exercising both `application/json` and `text/event-stream` SSE responses, plus verifying custom auth header delivery and `DELETE` teardown)
- [x] Add e2e test coverage in `e2e/browser.spec.mjs` / `e2e/integration.spec.mjs` configuring an HTTP MCP server via Settings → MCP, attaching it to a bot, running a live tool call round-trip, and verifying secret headers stay masked
- [x] Update documentation (`ARCHITECTURE.md`, `AGENTS.md` if any new invariants apply, and `docs/plans/completed/plugin-api.md` as-built note) to reflect HTTP MCP transport support

## Summary of Changes

- Added a local mock Streamable HTTP MCP server (`mcpHttp`) and `case:mcp_json` / `case:mcp_sse` scripted model scenarios to `e2e/services.mjs`, supporting `initialize` (with `Mcp-Session-Id` & `MCP-Protocol-Version`), `notifications/initialized`, `tools/list`, `tools/call` (both `application/json` and `text/event-stream` SSE responses), custom `Authorization` / `X-Custom-Trace` header verification, and `DELETE` session teardown.
- Updated `E2E_TRUNCATE_SQL` in `e2e/lib.mjs` to include `mcp_server`, `account_session`, `api_key`, and `account`.
- Added end-to-end test `mcp-http: Settings UI, masked headers, JSON + SSE tool calls, DELETE teardown` in `e2e/browser.spec.mjs` verifying Settings → MCP HTTP creation, masked headers, Edit header clear/keep, bot attachment, live JSON + SSE tool calls with inert hostile-text output, and `DELETE` teardown on disable (`node e2e/browser.spec.mjs`: 32 passed, 0 failed).
- Updated `ARCHITECTURE.md`, `AGENTS.md`, and `docs/plans/completed/plugin-api.md` with Streamable HTTP MCP transport architecture, invariants, and as-built notes.
