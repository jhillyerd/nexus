---
# nexus-orbl
title: Match Account primary submit button size to compact Settings scale
status: completed
type: bug
priority: normal
created_at: 2026-12-29T19:37:19Z
updated_at: 2026-12-29T19:40:10Z
---

The Create API key (and Update password) primary submit buttons in Settings → Account inherit the full `#app button` 1rem font-size and `.42rem .8rem` padding, making Create API key noticeably taller and heavier than the adjacent `.8rem` form controls and other Settings CTAs.

- [x] Add compact `font-size: var(--nexus-text-sm)` and `padding: .3rem .75rem` to `#app #account-pw-submit, #app #api-key-create-submit` in `src/nexus/ui/page.gleam`
- [x] Update the CSS assertion in `test/ui_test.gleam`
- [x] Format and run `gleam test`

## Summary of Changes

- Added `font-size: var(--nexus-text-sm); padding: .3rem .75rem;` to `#app #account-pw-submit, #app #api-key-create-submit` in `src/nexus/ui/page.gleam` so the Create API key (and Update password) submit buttons match the compact `.8rem` Settings scale and align cleanly with the adjacent `.api-key-create-fields` selects.
- Updated `settings_recritique_p0_p1_f1_to_f6_f9_f10_test` in `test/ui_test.gleam`.
- Verified `gleam format --check src test` and `gleam test` (1421 passed).
