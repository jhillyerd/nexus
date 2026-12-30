---
# nexus-orlb
title: Adapt Settings Skills panel for responsive layouts, touch targets, and keyboard scrolling
status: completed
type: task
priority: normal
created_at: 2026-12-30T04:28:47Z
updated_at: 2026-12-30T04:59:00Z
---

Adapt the Settings Skills panel per impeccable audit findings:
- [x] Add checkbox-field class to executable script (+x) checkbox labels for 44px coarse-pointer touch target floor
- [x] Add #app .skill-file-toggle to @media (pointer: fine) 24px minimum target-size rule
- [x] Add flex-wrap: wrap to #app .skill-files-head so the heading and Add file button wrap on narrow viewports
- [x] Make scrollable .skill-file-pre keyboard-focusable (tabindex=0, role=region, aria-label) with :focus-visible outline
- [x] Add regression tests and verify with gleam format --check and gleam test

## Summary of Changes

Adapted the Settings → Skills panel for responsive viewports, coarse/fine pointer target sizes, and keyboard scrolling:
- Added `checkbox-field` class to both executable script (`+x`) checkbox labels in `src/nexus/ui/settings.gleam` and aligned them with flex layout in `src/nexus/ui/page.gleam` so coarse-pointer devices get the 44px touch-target floor.
- Added `#app .skill-file-toggle` to the `@media (pointer: fine)` 24px minimum target-size rule (WCAG 2.5.8).
- Added `flex-wrap: wrap` to `#app .skill-files-head` so the heading and Add file button wrap cleanly on narrow viewports and at 200% text zoom.
- Made scrollable `.skill-file-pre` blocks keyboard-focusable (`tabindex="0"`, `role="region"`, `aria-label`) with a solid `--pico-primary` `:focus-visible` outline.
- Extended `test/ui_test.gleam` regression tests and verified formatting and tests.
