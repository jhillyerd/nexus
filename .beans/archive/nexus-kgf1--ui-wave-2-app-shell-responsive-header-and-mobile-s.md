---
# nexus-kgf1
title: 'UI Wave 2: App shell, responsive header, and mobile sidebar drawer'
status: completed
type: task
priority: high
tags:
    - ui
    - wave-2
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-02T23:16:08Z
parent: nexus-y7m6
blocked_by:
    - nexus-1ihi
---

Fix the outer application frame, header overflow, and mobile viewport layout so desktop and 390px mobile screens have clean geometry before editing inner sidebar or modal markup.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`
**Suggested Impeccable command:** `/impeccable adapt`
**Findings covered:** `F3` (P0), `F7`, `F23` (header `"Info"` casing/label), `F24`

## Checklist

- [x] **F3 (P0) — Fix overflowing header & mobile clipping (`Settings` off-screen at 390px):**
  - Switch `<header>` to `align-items: center`.
  - Add `min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 0 1 auto` on `#model` and `#crumb` so long titles never wrap 1 word per line.
  - Add a `@media (max-width: 900px)` header layout that keeps `Settings`, drawer toggle, title, and status accessible with zero horizontal overflow at `390×844`.
- [x] **F7 — Replace permanent `40dvh` stacked mobile sidebar with a collapsible drawer:**
  - Below `900px`, hide `#sidebar` behind a `"Threads"` toggle button in `<header>` (slide-over/overlay drawer with backdrop, auto-closing on thread selection or `New`), giving `#chat` full viewport height while reading and composing.
- [x] **F23 (partial) — Normalize header `Info` button casing & ARIA:** Capitalize `"Info"` to match `"Settings"`/`"New"`, and omit `"— 0 running"` from its `aria-label` when zero channels are running.
- [x] **F24 — Surface idle channel count on `#info-btn` and remove `#composer-hints` boilerplate:** Show a quiet total-channel count on `#info-btn` at rest when channels exist (shifting to live accent badge when `running > 0`) and remove the permanent `"Channels are hidden from the sidebar — they live under info"` footer strip on parent threads (keep contextual banner when viewing a child channel).
- [x] **Verify:** Run `gleam test` and visually verify `1280×800` and `390×844` (light & dark) — zero horizontal overflow, `Settings` reachable, full-height chat on mobile.

## Summary of Changes

- **Responsive header & overflow fix (`F3`):** Switched `<header>` to `align-items: center`, grouped thread context (`#crumb`, `#model`, `.ch-archived-chip`, `#info-btn`, `#context-usage`) inside `.header-context`, applied `min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 0 1 auto` to `#model` and `#crumb` so long titles never wrap 1 word per line, and added a `@media (max-width: 900px)` two-row header layout (`Threads`, `nexus`, `.conn`, `Settings` on row 1; ellipsized title + `Info`/`usage` on row 2) with zero horizontal overflow at `390×844`.
- **Collapsible mobile sidebar drawer (`F7`):** Replaced the permanent `40dvh` mobile sidebar cap with a Lustre-driven slide-over drawer (`drawer_open: Bool`, `DrawerToggled`, `DrawerClosed`), `#drawer-toggle` (`"Threads"`) in `<header>`, `#drawer-close` (`×`) in `.section-head`, and `#drawer-backdrop` styled with Pico's `--pico-modal-overlay-background-color`. The drawer auto-closes on `Select` (including re-selecting the open thread), `NewThreadToggled`, `SettingsToggled`, and `PaneToggled` while staying open during sidebar filtering/archive toggles, giving `#chat` full viewport height (`736px` / 87% of `844px`).
- **Header `Info` casing, ARIA & idle channel count (`F23`, `F24`):** Capitalized `"Info"`, omitted `"— 0 running"` from `aria-label` when no channels are running (`"Thread info"` at 0, `"Thread info — N channel(s)"` when idle), surfaced a quiet muted total-channel pill (`<span class="n idle">N</span>`) at rest shifting to the live Signal Blue running badge when `running > 0`, and removed the permanent `#hint-parent` footer boilerplate from `composer_hints` (retaining `#hint-child` when viewing a child channel).
- **Tests & docs:** Added `mobile_sidebar_drawer_lifecycle_test` in `test/ui_test.gleam`, updated `badge_counts_running_channels_test`, `deleted_bot_label_falls_back_to_title_test`, `composer_hints_follow_context_test`, `test/web_test.gleam`, `e2e/browser.spec.mjs`, and `.impeccable/design-full.md`.
- **Verification:** `gleam test` (1243 passed, 0 failures), `gleam format --check`, `impeccable detect` (`[]`), `node --check e2e/browser.spec.mjs`, and headless Chromium visual/geometry/contrast checks at `1280×800` and `390×844` (light & dark, drawer closed/open, SettingsView) — 0px overflow, `Settings` in-view, 0 WCAG AA failures.
