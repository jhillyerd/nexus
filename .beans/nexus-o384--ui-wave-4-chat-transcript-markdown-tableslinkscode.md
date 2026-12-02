---
# nexus-o384
title: 'UI Wave 4: Chat transcript, markdown tables/links/code, and composer'
status: todo
type: task
priority: normal
tags:
    - ui
    - wave-4
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-02T22:14:38Z
parent: nexus-y7m6
blocked_by:
    - nexus-82s7
---

Refine the central reading and writing lane (`#log`, `.chip-row`, `#composer`, and markdown rendering) in one clean pass.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/markdown.gleam`, `src/nexus/ui/page.gleam`
**Suggested Impeccable commands:** `/impeccable polish`, `/impeccable clarify`
**Findings covered:** `F2`, `F14`, `F21`, `F22` (markdown code blocks), `F10`, `F18` (`#input` accessible name), `F27`, `F31`, `F23` (humanize `iter/guard`)

## Checklist

- [ ] **F2 — Pair tool-call chip status with non-color glyphs:** Add visible status indicators (`⋯` running, `✓` done, `✕` failed + subtle error text on failure) inside `.turn.tool` chips so status never relies on border color alone.
- [ ] **F14 — Wrap markdown tables in horizontal scroll containers:** Wrap `html.table(...)` in `<div class="overflow-auto">` in `markdown.gleam:144` with `max-width: 100%` so multi-column tables never blow out narrow/390px bubbles.
- [ ] **F21 — Open external markdown links in a new tab:** Add `target="_blank" rel="noopener noreferrer"` on `http:`/`https:` anchors in `markdown.gleam` (keeping relative paths, `#anchors`, and `mailto:` in-page) so clicks don't drop the `/ws` session and unsent drafts.
- [ ] **F22 (markdown) — Add language label & Copy button to fenced code blocks:** Render a quiet code-block header carrying the optional language label + delegated `Copy` button (reusing `pairing_js`'s zero-CDN shadow-DOM clipboard pattern).
- [ ] **F10 — Fix `aria-live` scoping on `#log` vs status regions:** Remove `aria-live="polite"` from `#log` (preventing per-token screen-reader flooding), add `role="status" aria-live="polite"` to `#loop-status`, `role="status" aria-live="assertive"` to `.conn`, and `role="alert"` to `.note.err`.
- [ ] **F18 (composer) — Add accessible name to composer textarea:** Add `aria-label="Message"` to `<textarea id="input">`.
- [ ] **F27 — Polish compose-new empty state:** Vertically center the empty-state prompt inside `#log`, fix copy from `"beside"` to `"above"`, and render an inline `"Open Settings"` button when `bot_list == []` instead of a fake `<select>` option.
- [ ] **F31 — Align `Send` button cleanly with `#composer`:** Align `#send` (`align-self: flex-end` or balanced height) to eliminate the awkward dead space under the CTA.
- [ ] **F23 (loop status) — Humanize `#loop-status` copy:** Replace raw `"iter 2/8 · tools"` / `"iter 8/8 · guard"` with clear operator wording (`"Step 2/8 · Running tools"`, `"Step 8/8 · Limit reached"`).
- [ ] **Verify:** Run `gleam test` (hostile-text + markdown tests) and inspect tables, code copy, tool chips, and compose-new at desktop + 390px mobile.
