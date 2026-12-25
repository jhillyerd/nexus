---
# nexus-kii5
title: Polish mobile thread view consistency
status: completed
type: task
priority: normal
created_at: 2026-12-25T17:16:41Z
updated_at: 2026-12-25T18:41:46Z
---

Audit and fix layout, spacing, header, composer, bubble, and touch-target inconsistencies in the mobile thread view.

- [x] Inspect current mobile thread view (code + rendered screenshots)
- [x] Fix inconsistencies in page.gleam and ui.gleam
- [x] Verify rendered mobile & desktop views and run gleam test + format

## Summary of Changes

Unified and tightened the mobile thread view in `src/nexus/ui/page.gleam` and added CSS contract coverage in `test/web_test.gleam`:
- Added `viewport-fit=cover` and `env(safe-area-inset-*)` padding across mobile header, drawer, `#log`, chat status/composer bars, `#jump-latest`, and bottom bar (including landscape notched screens).
- Unified the horizontal rail to `.75rem` across header, `#log`, status/archive/offline/read-only bars, `#composer-bot`, `#composer`, and `#composer-hints`, and styled `#readonly-role-bar`.
- Separated the mobile header's global bar from `.header-context` with an adaptive hairline divider, enabled clean wrapping so channel breadcrumbs + badges never crush `#model`, gave `#model` readable weight and flex-basis, and matched `#context-usage.usage-pill` radius to `#info-btn` on coarse pointers.
- Aligned coarse-pointer reasoning/bot/compaction `details > summary` chips to the same 44px centered height as tool chips, tightened `.code-head` padding on touch, and fixed `details.turn.reasoning` max-width clamping.
- Differentiated mobile user bubbles (`88%` max-width) from full-width assistant bubbles, attached `#composer-bot` to the composer dock, and upgraded the mobile composer to an auto-sizing 16px textarea with horizontal action buttons (preventing iOS focus zoom and reclaiming vertical space).
- Fixed explicit `[data-theme=dark]` missing base typography/spacing scale tokens, hid desktop-only `#shortcuts-legend` on touch-only devices (`hover: none` + `pointer: coarse`), centered Thread Info channel rows and coarse-pointer dialog close buttons, and stacked `.info-pop .kv` rows below `560px`.
