---
# nexus-48d0
title: Fix P1 UX and accessibility findings in Settings Schedules panel
status: completed
type: feature
priority: normal
created_at: 2026-12-31T19:03:33Z
updated_at: 2026-12-31T19:08:27Z
---

Address all 7 P1 findings (F1-F7) from the Impeccable critique of src/nexus/ui/settings_schedules.gleam:

- [x] F1: Add title to disabled #add-schedule when bots == [] and render a dedicated empty state with a Go to Bots CTA
- [x] F2: Track RunsLoading | RunsOk | RunsFailed per schedule so expanding History shows Loading... or inline error + Retry instead of false No runs recorded yet
- [x] F3: Replace ~600-option native timezone <select> with a searchable input+datalist pinning current/default timezone + UTC at top with validation
- [x] F4: Replace dom/dow jargon with plain field labels and add 4 compact cron preset buttons (Hourly, Daily 9:00, Weekdays 9:00, Weekly Mon 9:00)
- [x] F5: Model cron_preview as PreviewLoading | PreviewOk | PreviewError (no blank trailing colon), add aria-live=polite, and wire id/role=alert/aria-invalid/aria-describedby on live parse errors
- [x] F6: Render run failure reasons in a stacked .schedule-run-notes block using .settings-error with an Error: prefix instead of .muted inline text
- [x] F7: Clarify Auto-archive label (Keep latest N run threads) and add concise 1-line helper hints for Thread mode and Auto-archive

## Summary of Changes
- Updated src/nexus/ui/settings_schedules.gleam with RunsState, CronPreview, TimezoneField, searchable timezone input+datalist, 4 cron presets with plain format hint, ARIA-wired live cron preview, Go to Bots empty-state CTA, high-contrast .schedule-run-notes error rendering, and clearer Thread mode / Keep latest N run threads copy.
- Routed GoToBotsClicked to BotsTab in src/nexus/ui.gleam.
- Added minimal #app-prefixed CSS for .schedule-run-notes, .schedule-run-err, and .schedule-cron-presets in src/nexus/ui/page.gleam.
- Updated and added unit tests in test/schedule_ui_test.gleam (1,475 passed, gleam format --check clean).
