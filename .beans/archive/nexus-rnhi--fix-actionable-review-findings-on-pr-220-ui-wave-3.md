---
# nexus-rnhi
title: 'Fix actionable review findings on PR #220 (UI wave 3)'
status: completed
type: bug
priority: normal
created_at: 2026-12-03T04:35:13Z
updated_at: 2026-12-03T04:59:55Z
---

Address cubic-dev-ai review findings: (1) design-full.md nav-thread-row padding token 0.3rem vs 0.35rem, (2) web_test hover guards too narrow (reject broader :hover .row-controls / :hover .thread-title patterns), (3) web_test 44px touch-target selectors not pinned inside @media (pointer: coarse), (4) ui.gleam failed archive leaves Undo banner armed / selection stale.

## Summary of Changes

All four cubic-dev-ai findings on PR #220 verified valid and fixed:

1. `.impeccable/design-full.md` — front-matter `nav-thread-row` token
   `padding` corrected `0.3rem` → `0.35rem` to match the prose and the CSS.
2. `test/web_test.gleam` hover guards broadened to reject the descendant
   patterns `:hover .row-controls` / `:hover .thread-title`, so
   `:not(...)`-decorated or `#app`-prefixed hover selectors fail too.
3. `test/web_test.gleam` coarse-pointer contract pinned: the 44px rule is
   asserted as one contiguous fragment from the `@media (pointer: coarse)`
   opening through the sidebar selectors and the `min-height` declaration,
   plus a split guard proving no `max(44px…)` rule exists above the
   breakpoint. Mutation-checked both guards (hoisted rule and `:not` hover
   rule now fail the suite).
4. `src/nexus/ui.gleam` — new `ArchiveFailed(id, reason)` msg +
   `archive_mutate_effect`: a refused archive clears the (now false) Undo
   banner, re-opens the still-active row when nothing else was selected
   meanwhile (guarded like `ArchiveUndoRestored`; the failure note survives
   the `Select` log reset), and logs the note. Pinned in
   `wave3_archive_undo_banner_and_restore_flow_test`.

`gleam test`: 1250 passed, no failures.
