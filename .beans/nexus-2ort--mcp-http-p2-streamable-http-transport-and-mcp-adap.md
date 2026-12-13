---
# nexus-2ort
title: 'MCP HTTP P2: Streamable HTTP transport and mcp_adapter integration'
status: completed
type: task
priority: normal
created_at: 2026-12-13T18:50:48Z
updated_at: 2026-12-13T19:34:38Z
parent: nexus-mvo7
blocked_by:
    - nexus-dntd
---

Implement the MCP Streamable HTTP client transport (MCP 2025-06-18) behind `mcp.Transport` and wire it into `mcp_adapter` (see #258).

- [ ] Implement Streamable HTTP transport in `src/nexus/tools/mcp_http.gleam` (new module; `mcp.gleam` keeps `McpTransport`/`Transport` types so P1/P3 references stay stable) using hackney (`src/nexus/llm/hackney.gleam`):
  - `POST` JSON-RPC frames to the configured URL with `Content-Type: application/json`, `Accept: application/json, text/event-stream`, `MCP-Protocol-Version`, configured custom headers, and `Mcp-Session-Id` once negotiated
  - Handle `202 Accepted` (for notifications such as `notifications/initialized` and `notifications/cancelled`), `application/json` single-response bodies, and `text/event-stream` SSE streams (parsing `data:` events into newline-delimited JSON-RPC frames), extracting/reusing the byte-level SSE framing proven in `src/nexus/llm/openai.gleam`'s pure `StreamFeeder` (UTF-8 chunk carry, BOM, `\r\n` normalization, bounded buffering aligned with `mcp.max_frame_bytes`) alongside `mcp.gleam`'s bounded newline frame parser, and keeping offline tests exercising that same pure parsing path
  - Enforce `mcp.max_frame_bytes` bounded reading during HTTP body/SSE accumulation so hostile servers cannot trigger unbounded memory growth
  - Capture `Mcp-Session-Id` from the `initialize` response, forward it on subsequent requests, handle `404` session-expired cleanly (degrading/surfacing an honest error), and send best-effort `DELETE` on graceful adapter stop
- [ ] Extend `mcp.Transport` (adding an optional graceful-close hook if needed) and wire `mcp_adapter.do_start` to open `Stdio` vs `Http` transports cleanly while preserving the existing actor state machine (handshake, `tools/list`, `tools/call`, cancellation, per-call deadlines, `Down` degradation)
- [x] Keep `gleam test` 100% offline/network-free: add unit tests in `test/mcp_test.gleam` covering SSE frame parsing, `application/json` responses, `202 Accepted`, `Mcp-Session-Id` propagation, HTTP error/404 handling, `max_frame_bytes` cap, and adapter lifecycle over the transport seam


## Summary of Changes

- Extracted shared byte-level SSE framing (UTF-8 chunk carry, BOM stripping, `\r\n` normalization, bounded buffering) into `src/nexus/support/sse.gleam` and refactored `src/nexus/llm/openai.gleam`'s `StreamFeeder` to delegate to it.
- Implemented the MCP 2025-06-18 Streamable HTTP client transport in `src/nexus/tools/mcp_http.gleam` over hackney async streaming (`nexus_boot_ffi.hackney_stream_start` + `hackney.selecting_http_message`):
  - `POST` JSON-RPC frames with `Content-Type: application/json`, `Accept: application/json, text/event-stream`, `MCP-Protocol-Version`, `Mcp-Session-Id` (once negotiated), and filtered custom headers.
  - Handles `202 Accepted` / `204 No Content`, `application/json` (pretty-print compacted, bounded by `max_frame_bytes`), and `text/event-stream` via `nexus/support/sse` (bounded by `max_frame_bytes`, closing the stream immediately on cap breach).
  - Captures `Mcp-Session-Id` synchronously before emitting response frames, handles `404` session-expired by emitting `mcp.Closed(...)` to degrade the adapter, surfaces non-2xx/network errors honestly per request, and sends best-effort `DELETE` on graceful `close()`.
- Extended `mcp.Transport` with a `close` hook and `mcp.TransportEvent` with `Closed(reason)`; wired `mcp_adapter.do_start` to open `mcp_http.open` for `mcp.Http` servers and invoke `t.close()` on `Stop`.
- Added 6 offline unit/lifecycle tests in `test/mcp_test.gleam` exercising the exact production decoding/framing path via `mcp_http.open_with_client` and `mcp_adapter.start_with_opener`; verified `gleam test` (1373 passed) and `gleam format --check src test`.
