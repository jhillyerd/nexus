---
# nexus-kgf1
title: 'UI Wave 2: App shell, responsive header, and mobile sidebar drawer'
status: todo
type: task
priority: high
tags:
    - ui
    - wave-2
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-02T22:14:38Z
parent: nexus-y7m6
blocked_by:
    - nexus-1ihi
---

Fix the outer application frame, header overflow, and mobile viewport layout so desktop and 390px mobile screens have clean geometry before editing inner sidebar or modal markup.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`
**Suggested Impeccable command:** `/impeccable adapt`
**Findings covered:** `F3` (P0), `F7`, `F23` (header `"Info"` casing/label), `F24`

## Checklist

- [ ] **F3 (P0) — Fix overflowing header & mobile clipping (`Settings` off-screen at 390px):**
  - Switch `<header>` to `align-items: center`.
  - Add `min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex: 0 1 auto` on `#model` and `#crumb` so long titles never wrap 1 word per line.
  - Add a `@media (max-width: 900px)` header layout that keeps `Settings`, drawer toggle, title, and status accessible with zero horizontal overflow at `390×844`.
- [ ] **F7 — Replace permanent `40dvh` stacked mobile sidebar with a collapsible drawer:**
  - Below `900px`, hide `#sidebar` behind a `"Threads"` toggle button in `<header>` (slide-over/overlay drawer with backdrop, auto-closing on thread selection or `New`), giving `#chat` full viewport height while reading and composing.
- [ ] **F23 (partial) — Normalize header `Info` button casing & ARIA:** Capitalize `"Info"` to match `"Settings"`/`"New"`, and omit `"— 0 running"` from its `aria-label` when zero channels are running.
- [ ] **F24 — Surface idle channel count on `#info-btn` and remove `#composer-hints` boilerplate:** Show a quiet total-channel count on `#info-btn` at rest when channels exist (shifting to live accent badge when `running > 0`) and remove the permanent `"Channels are hidden from the sidebar — they live under info"` footer strip on parent threads (keep contextual banner when viewing a child channel).
- [ ] **Verify:** Run `gleam test` and visually verify `1280×800` and `390×844` (light & dark) — zero horizontal overflow, `Settings` reachable, full-height chat on mobile.
