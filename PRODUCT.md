# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Users

Self-hosting technical operators — starting with the author and extending to broader open-source self-hosters — who run their own AI assistant on a personal server, workstation, or NixOS host. They use nexus daily across desktop and mobile web browsers as a personal assistant first and a coding agent second, frequently pairing small local LLMs (Ollama, llama.cpp, vLLM) with hosted OpenAI-compatible endpoints.

## Product Purpose

nexus is a self-hosted personal assistant and agent harness built in Gleam on the BEAM. It provides durable, searchable, multi-bot conversation threads with tool execution, inter-bot channels, sandboxed local workspaces, and remote node TUI attachments — while preserving strict append-only request encoding so small local LLMs get maximum KV prefix-cache reuse. Success means fast, reliable, low-latency daily assistant and coding workflows that remain transparent, inspectable, and completely under the operator's control.

## Positioning

Unlike cloud-hosted chat wrappers or general-purpose agent frameworks that rebuild prompts dynamically and break local KV caches, nexus combines OTP actor supervision with a strict byte-stable append-only transcript contract, per-thread frozen toolsets, first-class inter-bot channels, NixOS-native deployment/sandboxing, and a zero-CDN, server-rendered Lustre WebSocket UI.

## Operating Context

- **Single-operator self-hosted deployment:** Runs locally (`http://127.0.0.1:8080/`) or on a LAN/NixOS host, optionally gated by a single bearer token (`NEXUS_UI_TOKEN`), backed by PostgreSQL.
- **Core workflows:** Configuring OpenAI-compatible `/v1` providers and bot templates in Settings; composing and organizing threads (pinning, tagging, filtering, archiving/restoring, shareable `/threads/<id>` URLs); streaming chat turns with collapsible reasoning traces and clickable tool-call chips that open full-call inspection dialogs; monitoring context-window usage and compaction; inspecting inter-bot DM channels and attaching/pairing remote `nexus-tui` workspace nodes from the thread info pane.
- **Companion terminal client:** `nexus-tui` lives in a separate repository (`github.com/jhillyerd/nexus-tui`) and pairs with threads via one-time pairing URLs over `/node/ws`.

## Capabilities and Constraints

- **Web architecture:** Lustre server component over `/ws` (one independent runtime per browser connection; no shared cross-tab UI state) mounted inside an open shadow root (`open_shadow_root(True)`), with a server-rendered HTML shell (`src/nexus/ui/page.gleam`) and small static helper scripts.
- **Hostile text invariant:** All model output, tool arguments/results, reasoning traces, and user-supplied data render strictly as Lustre text nodes — no `innerHTML` anywhere.
- **Fully offline, self-hosted assets:** Zero public CDNs or external runtime URLs; all stylesheets and scripts (including vendored Pico CSS v2.1.1 in `priv/pico.min.css`) are served by nexus itself and guarded by offline tests.
- **Server-authoritative transcript & timestamps:** UI commit/rollback mirrors server-side turn commit rules, and message timestamps derive exclusively from server-side sidecar stamps (client scripts only re-age relative labels and localize tooltips).
- **Bot-only threads & frozen toolsets:** Every thread is created from a bot template and freezes its toolset at creation; threads cannot silently mutate their tool definitions mid-conversation.
- **Terminology:** Use **thread** (not session), **bot**, **provider**, **channel** (second-class inter-bot DM thread under a parent thread), **environment** / **workspace**, and **compaction**.

## Brand Commitments

- **Name:** `nexus` (lowercase in product headings and title).
- **Voice:** Concise, direct, technical utility copy — plain labels, factual status messages, and actionable errors without marketing fluff or filler.

## Evidence on Hand

- Implemented web UI in `src/nexus/ui.gleam`, `src/nexus/ui/settings.gleam`, `src/nexus/ui/page.gleam`, `src/nexus/ui/markdown.gleam`, and `src/nexus/ui/runtime.gleam`, styled on top of vendored `priv/pico.min.css`.
- Offline unit/UI regression tests (`gleam test`, `test/ui_test.gleam`) and Playwright browser/integration suites (`e2e/`).
- Project documentation: `README.md`, `AGENTS.md`, `ARCHITECTURE.md`, and `docs/`.
- No marketing site, testimonials, customer logos, pricing tiers, or third-party benchmarks exist — do not fabricate any.

## Product Principles

1. **Personal assistant first, coding agent second:** Optimize daily reading, composing, and multi-thread organization while keeping tool inspection, workspaces, and bot channels one click away rather than cluttering every turn.
2. **Inspectable truth over magic:** Show real connection state, context usage, tool arguments/results, reasoning, and compaction cutoffs clearly without hiding failure modes or inventing optimistic server state.
3. **Self-hosted resilience:** Everything must work offline, without external CDNs, across reloads/reconnects, and with minimal client-side complexity.
4. **KV-cache and security invariants are non-negotiable:** UI changes must never break hostile-text rendering, open shadow DOM testability, per-connection state isolation, or byte-stable transcript rules.

## Accessibility & Inclusion

Pragmatic utility standard across desktop and mobile web:
- WCAG AA text and control contrast across both light and dark OS color schemes (`prefers-color-scheme`).
- Full keyboard reachability (including `:focus-within` disclosure of on-demand thread controls and keyboard-navigable comboboxes).
- Color-independent status communication (every color dot or state tint pairs with a readable text label such as `connected`/`offline` or tool status text).
- Vestibular safety via `prefers-reduced-motion: reduce` (disabling animations such as the running-channel pulse).
