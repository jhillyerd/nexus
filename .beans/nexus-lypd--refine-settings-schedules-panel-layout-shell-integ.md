---
# nexus-lypd
title: Refine Settings Schedules panel layout, shell integration, and operator UX
status: completed
type: task
priority: normal
created_at: 2026-12-31T00:35:07Z
updated_at: 2026-12-31T03:20:06Z
---

Address P0 and P1 findings (F1-F8) from the Impeccable critique of the Settings -> Schedules panel.

## Tasks
- [x] Layout foundation (F2, F15): replace 19 phantom CSS classes and bare `<article>` cards with flat nexus Settings primitives, `.mono-meta` telemetry, 2-line prompt clamp, and responsive runs table wrapper
- [x] Harden (F1, F5, F6, F7): migrate create/edit form to `settings_editor_shell` with dirty-form discard guard, route notices through always-mounted `#settings-status`/`#settings-alert` with Retry, and replace global `busy` lock with per-action pending state + live run-history refresh
- [x] Distill (F4): move History to a collapsible card footer, add schedule-scoped `aria-label`s, and wire `.schedule-row` into `inline_focus_js`
- [x] Clarify (F3, F8): format schedule timestamps in configured timezone, distinguish Auto-disabled with recovery guidance, and handle deleted bots cleanly
- [x] Polish: final token/responsive/test verification and close critique snapshot

## Summary of Changes

- Replaced phantom schedule CSS classes and bare `<article>` cards with flat nexus Settings primitives, `.mono-meta` telemetry, 2-line clamped prompts, and a scrollable runs table wrapper.
- Migrated schedule create/edit to `settings_editor_shell` with dirty-form discard confirmation, routed notices through always-mounted `#settings-status` / `#settings-alert` (with Retry), and replaced the global busy lock with per-action pending state, watchdogs, and live run-history refresh.
- Distilled card controls into a collapsible `.schedule-footer` History toggle with schedule-scoped `aria-label`s and wired `.schedule-row` into `inline_focus_js`.
- Formatted schedule timestamps in the schedule's configured timezone (with clean UTC fallback), distinguished Auto-disabled with recovery guidance, and handled deleted bots cleanly in cards and edit forms.
- Final polish: fixed card heading hierarchy (`<h2>` -> `<h3>` -> `<h4>`) with `#app .schedule-row h3.provider-name` styling, added `aria-label="Recent runs"` and `scope="col"` headers plus semantic text-paired status badges to the runs table, included schedule names in `RunNowDone` and `Deleted` notices, gated schedule hover styles in `@media (hover: hover)`, added `tabular-nums` to the runs table, and enforced the 24px fine-pointer target floor on `.schedule-history-toggle`.
- Verified with `gleam format --check src test` and `gleam test`.
