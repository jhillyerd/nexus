---
# nexus-o384
title: 'UI Wave 4: Chat transcript, markdown tables/links/code, and composer'
status: completed
type: task
priority: normal
tags:
    - ui
    - wave-4
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-03T01:12:02Z
parent: nexus-y7m6
blocked_by:
    - nexus-82s7
---

Refine the central reading and writing lane (`#log`, `.chip-row`, `#composer`, and markdown rendering) in one clean pass.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/markdown.gleam`, `src/nexus/ui/page.gleam`
**Suggested Impeccable commands:** `/impeccable polish`, `/impeccable clarify`
**Findings covered:** `F2`, `F14`, `F21`, `F22` (markdown code blocks), `F10`, `F18` (`#input` accessible name), `F27`, `F31`, `F23` (humanize `iter/guard`)

## Checklist

- [x] **F2 — Pair tool-call chip status with non-color glyphs:** Add visible status indicators (`⋯` running, `✓` done, `✕` failed + subtle error text on failure) inside `.turn.tool` chips so status never relies on border color alone.
- [x] **F14 — Wrap markdown tables in horizontal scroll containers:** Wrap `html.table(...)` in `<div class="overflow-auto">` in `markdown.gleam:144` with `max-width: 100%` so multi-column tables never blow out narrow/390px bubbles.
- [x] **F21 — Open external markdown links in a new tab:** Add `target="_blank" rel="noopener noreferrer"` on `http:`/`https:` anchors in `markdown.gleam` (keeping relative paths, `#anchors`, and `mailto:` in-page) so clicks don't drop the `/ws` session and unsent drafts.
- [x] **F22 (markdown) — Add language label & Copy button to fenced code blocks:** Render a quiet code-block header carrying the optional language label + delegated `Copy` button (reusing `pairing_js`'s zero-CDN shadow-DOM clipboard pattern).
- [x] **F10 — Fix `aria-live` scoping on `#log` vs status regions:** Remove `aria-live="polite"` from `#log` (preventing per-token screen-reader flooding), add `role="status" aria-live="polite"` to `#loop-status`, `role="status" aria-live="assertive"` to `.conn`, and `role="alert"` to `.note.err`.
- [x] **F18 (composer) — Add accessible name to composer textarea:** Add `aria-label="Message"` to `<textarea id="input">`.
- [x] **F27 — Polish compose-new empty state:** Vertically center the empty-state prompt inside `#log`, fix copy from `"beside"` to `"above"`, and render an inline `"Open Settings"` button when `bot_list == []` instead of a fake `<select>` option.
- [x] **F31 — Align `Send` button cleanly with `#composer`:** Align `#send` (`align-self: flex-end` or balanced height) to eliminate the awkward dead space under the CTA.
- [x] **F23 (loop status) — Humanize `#loop-status` copy:** Replace raw `"iter 2/8 · tools"` / `"iter 8/8 · guard"` with clear operator wording (`"Step 2/8 · Running tools"`, `"Step 8/8 · Limit reached"`).
- [x] **Verify:** Run `gleam test` (hostile-text + markdown tests) and inspect tables, code copy, tool chips, and compose-new at desktop + 390px mobile.

## Summary of Changes

- **Tool-call chip status glyphs (F2):** Added non-color status glyphs (`⋯` running, `✓` completed, `✕` failed + subtle `failed` text on failure) to committed and pending `.turn.tool` chips in `src/nexus/ui.gleam`, styled with `inline-flex` and theme-adaptive `--nexus-status-*` tokens in `src/nexus/ui/page.gleam`.
- **Scrollable markdown tables (F14):** Wrapped rendered GFM tables in `<div class="overflow-auto">` in `src/nexus/ui/markdown.gleam`, clamped `.turn` / `details.turn.bot` to `max-width: min(46rem, 100%)`, and added `overflow-x: auto` and `font-variant-numeric: tabular-nums` rules in `src/nexus/ui/page.gleam`.
- **External markdown links (F21):** Added `target="_blank" rel="noopener noreferrer"` to `http:`/`https:` anchors (including links, autolinks, and image links) in `src/nexus/ui/markdown.gleam` while keeping relative paths, `#anchors`, and `mailto:` in-page.
- **Code block headers & copy button (F22):** Wrapped code blocks in `.code-block` with a quiet `.code-head` carrying the escaped first-token language label and a `[data-code-copy]` button; extended `pairing_js()` in `src/nexus/ui/page.gleam` to handle shadow-DOM clipboard copy with fallback, timer reset, focus restoration, and 44px coarse-pointer targets.
- **ARIA live-region scoping & composer label (F10, F18):** Removed `aria-live="polite"` from `#log`, added `role="status" aria-live="polite"` to `#loop-status` (in all states) and `.conn`, `role="alert"` to `.note.err`, and `aria-label="Message"` to `<textarea id="input">`.
- **Compose-new empty state & composer alignment (F27, F31):** Vertically centered `.note.empty-state` inside `.conversation`, corrected `"beside"` copy to `"above"`, replaced the fake empty `<select>` option in `#composer-bot` with an inline `"Open Settings"` button (`#open-settings-empty`), and bottom-aligned `#composer` `.buttons` (`align-items: flex-end` / `align-self: flex-end`).
- **Humanized loop status copy (F23):** Added `ui.loop_status_label` mapping `"request"`, `"tools"`, and `"guard"` to `"Step N/M · Waiting for model"`, `"Step N/M · Running tools"`, and `"Step N/M · Limit reached"`.
- **Verification:** Updated and expanded `test/markdown_test.gleam`, `test/ui_test.gleam`, and `test/web_test.gleam`; verified `gleam format --check` and `gleam test` (automated unit/hostile-text/CSS contract tests only — manual desktop and 390px browser visual inspection was not run in this pass).
- **Review follow-ups:** Treated protocol-relative and backslash network-path (`//`, `\\`, `/\`, `\/`) markdown destinations as external links (`target="_blank" rel="noopener noreferrer"`), switched `#loop-status` from `hidden` (`display: none`) to `.sr-only` with terminal completion notices (`"Reply complete"`, `"Reply stopped"`, `"Context compacted"`), aligned `.conn` to `aria-live="polite"` to match `role="status"`, replaced raw unknown loop phase passthrough with `"Working"`, strengthened hostile fence-lang `aria-label` escaping tests, and removed the unused `.composer-bot-empty` class.
