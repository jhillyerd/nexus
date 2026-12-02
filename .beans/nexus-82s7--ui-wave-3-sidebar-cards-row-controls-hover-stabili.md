---
# nexus-82s7
title: 'UI Wave 3: Sidebar cards, row controls, hover stability, and list ARIA'
status: todo
type: task
priority: normal
tags:
    - ui
    - wave-3
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-02T22:14:38Z
parent: nexus-y7m6
blocked_by:
    - nexus-kgf1
---

Overhaul `#sidebar` and `.thread-row` in a single pass to eliminate layout jitter, visual clutter, tiny targets, and broken list ARIA.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`, `src/nexus/ui/settings.gleam`
**Suggested Impeccable commands:** `/impeccable distill`, `/impeccable polish`
**Findings covered:** `F9`, `F30`, `F16`, `F8` (sidebar targets/gaps), `F17`, `F18` (sidebar list/labels), `F28` (inline input focus + sidebar live ages)

## Checklist

- [ ] **F9 — Eliminate 35–60px vertical hover reflow jitter:** Stop flipping `.row-controls` visibility and unwrapping `.thread-title` on `:hover`; keep row height stable across pointer movement (show controls only on `.selected` / `:focus-within` or via a fixed-size corner trigger).
- [ ] **F30 — Remove box-in-a-box double border on selected thread cards:** Unify border styling on `.thread-row` so `.thread-row.selected` no longer wraps a bordered outer frame around a bordered `button.thread-item`.
- [ ] **F16 — Reduce action density & style `Delete` as `.danger`:** Reduce the 5 equal-weight inline buttons (`Unpin`, `Rename`, `Tags`, `Archive`, `Delete`) to ≤4 visible choices (e.g., compact overflow menu or clear primary/secondary grouping) and style `Delete` with `.ctl.danger`.
- [ ] **F8 (sidebar) — Fix cramped sidebar touch targets & gaps:** Ensure `.ctl`, `.tag-chip`, `#filter-clear`, and `#show-archived` have comfortable spacing (`gap: .4rem`) and coarse-pointer 44px tap areas.
- [ ] **F17 — Add archive Undo banner & CASCADE channel-loss delete warning:** Show an inline `"Thread archived — [Undo]"` banner when archiving the open thread, and warn explicitly in Delete confirmation when a parent thread has child bot channels that will be CASCADE-deleted.
- [ ] **F18 (sidebar) — Fix ARIA list semantics & accessible names:** Pair `role="list"` with `role="listitem"` (or semantic `<ul>`/`<li>` per bucket), replace raw thread IDs (`"New title for s6"`) with thread titles in inline Rename/Tags/control `aria-label`s, and add `aria-hidden="true"` to decorative `📌` glyphs.
- [ ] **F28 (sidebar) — Focus inline editors & live-age sidebar timestamps:** Focus the revealed `<input>` when opening inline Rename/Tags, and render `.thread-sub` relative ages via `<time data-epoch>` so `timestamps_js` keeps them fresh.
- [ ] **Verify:** Run `gleam test` (especially `test/ui_test.gleam`) and check hover stability, keyboard navigation, and delete/archive flows live.
