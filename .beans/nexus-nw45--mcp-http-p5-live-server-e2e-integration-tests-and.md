---
# nexus-nw45
title: 'MCP HTTP P5: live-server e2e integration tests and documentation'
status: todo
type: task
priority: normal
created_at: 2026-12-13T18:51:03Z
updated_at: 2026-12-13T18:51:03Z
parent: nexus-mvo7
blocked_by:
    - nexus-w0vv
---

Add live-server end-to-end test coverage for MCP Streamable HTTP transport and update repo docs (see #258).

- [ ] Add a local mock HTTP MCP server fixture in `e2e/` supporting `initialize` (with `Mcp-Session-Id`), `notifications/initialized`, `tools/list`, `tools/call` (exercising both `application/json` and `text/event-stream` SSE responses, plus verifying custom auth header delivery and `DELETE` teardown)
- [ ] Add e2e test coverage in `e2e/browser.spec.mjs` / `e2e/integration.spec.mjs` configuring an HTTP MCP server via Settings → MCP, attaching it to a bot, running a live tool call round-trip, and verifying secret headers stay masked
- [ ] Update documentation (`ARCHITECTURE.md`, `AGENTS.md` if any new invariants apply, and `docs/plans/completed/plugin-api.md` as-built note) to reflect HTTP MCP transport support
