---
# nexus-5n5g
title: Optimize Settings Skills panel state updates and keyed file list
status: completed
type: task
priority: normal
created_at: 2026-12-30T05:17:31Z
updated_at: 2026-12-30T05:18:15Z
---

Optimize the Settings Skills panel per impeccable audit findings:
- [x] Remove redundant SkillsChanged signal when opening a skill via SkillEditToggled
- [x] Key .skill-file-list by f.path using keyed.element so add/delete diffs reuse DOM nodes
- [x] Add regression tests and verify with gleam format --check and gleam test

## Summary of Changes

Optimized Settings → Skills state updates and bundled-file DOM diffing:
- Stopped emitting `SkillsChanged` on `SkillEditToggled` open in `src/nexus/ui/settings.gleam`, avoiding a redundant `list_skills` server round-trip and full skills list re-render on every View/Edit click.
- Switched `.skill-file-list` from unkeyed `html.div` to `keyed.element` keyed by `f.path`, matching `.skill-list` so Lustre reuses DOM nodes on file insert/delete.
- Added an assertion in `test/ui_test.gleam` verifying `skills_gen` does not increment when opening a skill to edit.
