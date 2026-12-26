---
# nexus-b6uc
title: Collapse completed thinking/tool chip rounds into an expandable chip
status: completed
type: feature
priority: normal
created_at: 2026-12-26T21:00:14Z
updated_at: 2026-12-26T21:06:48Z
---

Wrap multi-chip rounds (consecutive thinking and tool call chips) in a collapsible container that stays expanded while the round is running and collapses into a single expandable summary chip as soon as the assistant response starts rendering.

## Tasks
- [x] Design and implement collapsible chip-group container in `src/nexus/ui.gleam`
- [x] Add CSS styling (including touch-target / mobile sizing) in `src/nexus/ui/page.gleam`
- [x] Update and add unit tests in `test/ui_test.gleam` and `test/web_test.gleam`
- [x] Run `gleam format --check src test` and `gleam test`

## Summary of Changes

- Wrapped runs of 2+ consecutive committed thinking/tool chips in `<details class="chip-group">` with a count-based summary label (`chip_group_summary`) and `.has-running` / `.has-failed` state classes in `src/nexus/ui.gleam`.
- Kept the trailing round expanded (`open`) while `model.streaming` is true and no visible response text has started rendering (`model.bubble` is `None` or `bubble_hidden`), then collapsed it automatically as soon as visible response text begins rendering (and on `TurnDone` / replay). Single-chip runs remain bare `.chip-row`.
- Styled `details.chip-group` in `src/nexus/ui/page.gleam` matching the dashed mono chip language and adding 44px touch-target sizing under `@media (pointer: coarse)`.
- Updated `e2e/browser.spec.mjs` transcript-order flattening and added unit/CSS tests in `test/ui_test.gleam` and `test/web_test.gleam` (1404 passed).
