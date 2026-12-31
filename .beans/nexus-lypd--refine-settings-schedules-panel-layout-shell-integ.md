---
# nexus-lypd
title: Refine Settings Schedules panel layout, shell integration, and operator UX
status: in-progress
type: task
priority: normal
created_at: 2026-12-31T00:35:07Z
updated_at: 2026-12-31T01:01:14Z
---

Address P0 and P1 findings (F1-F8) from the Impeccable critique of the Settings -> Schedules panel.

## Tasks
- [x] Layout foundation (F2, F15): replace 19 phantom CSS classes and bare `<article>` cards with flat nexus Settings primitives, `.mono-meta` telemetry, 2-line prompt clamp, and responsive runs table wrapper
- [x] Harden (F1, F5, F6, F7): migrate create/edit form to `settings_editor_shell` with dirty-form discard guard, route notices through always-mounted `#settings-status`/`#settings-alert` with Retry, and replace global `busy` lock with per-action pending state + live run-history refresh
- [ ] Distill (F4): move History to a collapsible card footer, add schedule-scoped `aria-label`s, and wire `.confirm-delete` into `inline_focus_js`
- [ ] Clarify (F3, F8): format schedule timestamps in configured timezone, distinguish Auto-disabled with recovery guidance, and handle deleted bots cleanly
- [ ] Polish: final token/responsive/test verification and close critique snapshot
