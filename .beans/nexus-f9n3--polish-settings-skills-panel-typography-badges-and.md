---
# nexus-f9n3
title: Polish Settings Skills panel typography, badges, and button hierarchy
status: completed
type: task
priority: normal
created_at: 2026-12-30T06:36:56Z
updated_at: 2026-12-30T06:37:37Z
---

Polish the Settings Skills panel per impeccable audit findings:
- [x] Define #app .mono-input CSS rule so Markdown instructions and bundled script textareas render in ui-monospace
- [x] Replace semantic-mismatched .badge.off on built-in skills with neutral .badge and dead .badge.on on +x scripts with .badge.ok
- [x] Align #add-skill-file, #save-skill-file, and #cancel-skill-file button sizing and primary Signal Blue hierarchy with Settings controls
- [x] Add regression tests and verify with gleam format --check and gleam test

## Summary of Changes

Polished Settings → Skills typography, badge semantics, and button hierarchy:
- Defined `#app .mono-input` in `src/nexus/ui/page.gleam` (`ui-monospace`, `--nexus-text-sm`, `line-height: 1.5`) so Markdown instructions and bundled script textareas render in monospace per DESIGN.md.
- Changed built-in skill badges from warning-colored `span_badge("off", ...)` to neutral `span_badge("", ...)`, and changed executable script badges from dead `span_badge("on", "+x")` to `span_badge("ok", "+x")`.
- Styled `#add-skill-file` with `settings-add-btn` / `settings-add-btn on`, removed dead `secondary` classes on `#cancel-skill-file`, and aligned `#save-skill-file` with Signal Blue primary styling and compact editor button padding.
- Extended `test/ui_test.gleam` regression tests and verified formatting and tests.
