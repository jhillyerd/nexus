---
# nexus-82s7
title: 'UI Wave 3: Sidebar cards, row controls, hover stability, and list ARIA'
status: completed
type: task
priority: normal
tags:
    - ui
    - wave-3
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-03T00:53:34Z
parent: nexus-y7m6
blocked_by:
    - nexus-kgf1
---

Overhaul `#sidebar` and `.thread-row` in a single pass to eliminate layout jitter, visual clutter, tiny targets, and broken list ARIA.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`, `src/nexus/ui/settings.gleam`
**Suggested Impeccable commands:** `/impeccable distill`, `/impeccable polish`
**Findings covered:** `F9`, `F30`, `F16`, `F8` (sidebar targets/gaps), `F17`, `F18` (sidebar list/labels), `F28` (inline input focus + sidebar live ages)

## Checklist

- [x] **F9 — Eliminate 35–60px vertical hover reflow jitter:** Stop flipping `.row-controls` visibility and unwrapping `.thread-title` on `:hover`; keep row height stable across pointer movement (show controls only on `.selected` / `:focus-within` or via a fixed-size corner trigger).
- [x] **F30 — Remove box-in-a-box double border on selected thread cards:** Unify border styling on `.thread-row` so `.thread-row.selected` no longer wraps a bordered outer frame around a bordered `button.thread-item`.
- [x] **F16 — Reduce action density & style `Delete` as `.danger`:** Reduce the 5 equal-weight inline buttons (`Unpin`, `Rename`, `Tags`, `Archive`, `Delete`) to ≤4 visible choices (e.g., compact overflow menu or clear primary/secondary grouping) and style `Delete` with `.ctl.danger`.
- [x] **F8 (sidebar) — Fix cramped sidebar touch targets & gaps:** Ensure `.ctl`, `.tag-chip`, `#filter-clear`, and `#show-archived` have comfortable spacing (`gap: .4rem`) and coarse-pointer 44px tap areas.
- [x] **F17 — Add archive Undo banner & CASCADE channel-loss delete warning:** Show an inline `"Thread archived — [Undo]"` banner when archiving the open thread, and warn explicitly in Delete confirmation when a parent thread has child bot channels that will be CASCADE-deleted.
- [x] **F18 (sidebar) — Fix ARIA list semantics & accessible names:** Pair `role="list"` with `role="listitem"` (or semantic `<ul>`/`<li>` per bucket), replace raw thread IDs (`"New title for s6"`) with thread titles in inline Rename/Tags/control `aria-label`s, and add `aria-hidden="true"` to decorative `📌` glyphs.
- [x] **F28 (sidebar) — Focus inline editors & live-age sidebar timestamps:** Focus the revealed `<input>` when opening inline Rename/Tags, and render `.thread-sub` relative ages via `<time data-epoch>` so `timestamps_js` keeps them fresh.
- [x] **Verify:** Run `gleam test` (especially `test/ui_test.gleam`) and check hover stability, keyboard navigation, and delete/archive flows live.

## Summary of Changes

- **Hover stability (F9):** Removed `:hover` reveals on `.row-controls` and `.thread-title` so hovering thread rows applies a subtle background tint only (0px vertical reflow); controls reveal on `.selected`, `:focus-within`, and `.row-active`, while truncated titles carry native `title` tooltips.
- **Unified thread card border (F30):** Stripped inner button chrome from `#app .thread-main` (with a crisp `:focus-visible` outline) and removed dead `.thread-item` rules so `.thread-row` owns a single unified card border.
- **Reduced action density & danger Delete (F16):** Grouped primary row actions to ≤4 visible buttons (`Pin`/`Unpin`, `Rename`, `Archive`/`Restore`, `More`) with a hairline-separated `.row-menu` overflow container holding `Tags` and `.ctl.danger` `Delete`. Added `control_labeled`, `danger_control`, and `danger_control_labeled` helpers in `src/nexus/ui/settings.gleam` and styled Settings bot/provider Delete controls with `.ctl.danger`.
- **Sidebar touch targets & spacing (F8):** Raised sidebar control/chip/editor gaps to `.4rem`, added comfortable padding on `.ctl`, `.tag-chip`, and `#filter-clear`, and ensured coarse-pointer 44px tap targets on `.ctl`, `.tag-chip`, `#filter-clear`, `#show-archived`, `.thread-main`, `.row-menu button`, and `#archive-undo` controls (plus matching 44px height on `#app .filter-box input`).
- **Archive Undo banner & CASCADE delete warning (F17):** Added inline `#archive-undo` (`Thread archived — <title>` + `Undo` + dismiss) when archiving the currently open thread, restoring and re-selecting via `ArchiveUndoRequested` / `ArchiveUndoRestored`. Added `DeleteChannelsLoaded` registry lookup (seeded immediately from `model.channels` for the open thread) so Delete confirmation warns explicitly when 1 or more child bot channels will be CASCADE-deleted.
- **ARIA list semantics & accessible names (F18):** Replaced broken outer `role="list"` with semantic per-bucket `<ul class="thread-group-list" aria-labelledby="group-...">` and `<li class="thread-row">`, replaced raw thread IDs with display titles in inline Rename/Tags/control `aria-label`s, marked `#show-archived` with `aria-pressed`, and wrapped decorative `📌` glyphs in `aria-hidden="true"`.
- **Inline editor focus & live-age sidebar timestamps (F28):** Added `autofocus` on open inline editors paired with static `inline_focus_js()` (focus/select on hidden→visible transitions + Escape-to-cancel) and switched `.thread-sub` ages to `<time class="ts-compact" data-epoch data-compact="true">` kept fresh by `timestamps_js()`.
- **Tests & Docs:** Updated existing sidebar/CSS assertions and added offline Wave 3 test suites in `test/ui_test.gleam` and `test/web_test.gleam` (1250 passed, 0 failures), updated `e2e/browser.spec.mjs` and `.impeccable/design-full.md`.

### OCR Review Fixes
- Guarded `ArchiveUndoRestored` on `archived_undo` still naming the restored thread (plus list membership) and added `ArchiveUndoFailed` so intervening `New`/`Dismiss`/`Select`/`Send` never gets hijacked by a late Undo reply.
- Added explicit `role="list"` on per-bucket `<ul class="thread-group-list">` elements so WebKit/Safari VoiceOver preserves list announcements under `list-style: none`.
- Scoped `inline_focus_js()` focus/select to only fire when focus is not already deliberately inside the form or on another row/composer, preventing focus theft across unkeyed DOM re-parents.
- Restored live-DOM accessible-name queries (`getByRole("button", { name: ... })`) in `e2e/browser.spec.mjs` and tightened Wave 3 unit assertions.
