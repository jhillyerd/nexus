---
# nexus-yv21
title: 'UI Wave 5: Dialog keyboard/ARIA, Thread Info telemetry, compaction, and Revoke safety'
status: todo
type: task
priority: high
tags:
    - ui
    - wave-5
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-02T22:23:51Z
parent: nexus-y7m6
blocked_by:
    - nexus-o384
---

Harden both inspection dialogs (`tool_pop` and `info_pane`), elevate nexus's flagship KV-cache & compaction instrumentation, and protect destructive node/grant revocation.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`
**Suggested Impeccable commands:** `/impeccable harden`, `/impeccable clarify`
**Findings covered:** `F1` (P0), `F28` (`tool_pop` header order + pane ages), `F22` (`tool_pop` Copy), `F5`, `F25`, `F6`, `F15`, `F23` (`"just now ago"` + env copy), `F20` (`env_loading`)

## Checklist

- [ ] **F1 (P0) — Add modal ARIA, `Escape` close, focus trap, and focus restoration to dialogs:**
  - Add `aria-modal="true"` and `aria-labelledby` on both `tool_pop` and `info_pane` `<dialog>` elements.
  - Add a small static `dialog_js()` helper in `page.gleam` (matching `combobox_js`) to focus newly opened dialogs, trap Tab, trigger `.close.click()` on `Escape`, and restore focus to the triggering element on close.
- [ ] **F28 (dialogs) — Align `tool_pop` header DOM order & live-age pane timestamps:** Put `<h2>` before `.close` in `tool_pop` (matching `info_pane`), and render channel `.age` / node `last_seen` via `<time data-epoch>`.
- [ ] **F22 (`tool_pop`) — Add Copy buttons to tool payloads:** Add delegated `Copy` buttons beside `Script`/`Arguments` and `Result` headings inside `tool_pop`.
- [ ] **F5 + F25 — Surface KV-cache telemetry & manual `/compact`:**
  - Make `#context-usage` interactive (clicking opens Thread Info `Details` / Context section).
  - Add a `Context & Cache` row in `info_pane` `Details` showing usage, last prompt tokens, and KV-cache hit rate (no longer trapped in a hover-only `title`), plus thread tags. *(Note: `ThreadSummary` in `src/nexus/thread.gleam` currently omits frozen toolset names — either add the lightweight `thread.gleam` / `thread_registry.gleam` plumbing here or split frozen toolset display into a follow-up bean.)*
  - Add a clickable `Compact context` action in Thread Info and a concise `/compact [focus]` tip when context reaches ≥80% warning.
- [ ] **F6 — Confirm & indicate pending state on `Revoke` (nodes & pairing grants):** Style `Revoke` with `.danger`, add inline 2-step confirmation (`Revoke? [Revoke now] [Cancel]`), disable with `"Revoking…"` while in flight, and note `"Takes effect on next disconnect"` on active rostered nodes.
- [ ] **F15 — Fix color-only channel running dots & ARIA:** Use distinct `●`/`○` glyphs + visible `"running"` pill when active, add `aria-hidden="true"` to decorative glyphs/chevrons, and include running/archived status in channel button `aria-label`s.
- [ ] **F23 (Thread Info) — Fix `"just now ago"` bug & normalize Environments copy:** Replace `rel_time(...) <> " ago"` (`ui.gleam:3933`) with `time_stamp(Some(summary.created_at))`, and normalize copy (`"Paired (disconnected)"`, `"Credentials revoked"`, `"Pairing…"`).
- [ ] **F20 (`env_loading`) — Add loading state for Thread Info Environments:** Track `env_loading: Bool` while `env_load_effect` fetches paired nodes/grants so the list doesn't flash empty before populating.
- [ ] **Verify:** Run `gleam test` and verify Escape/Tab modal behavior, Copy buttons, Context/Compaction UI, and Revoke confirmation live.
