---
# nexus-f2b7
title: Scheduled tasks (cron & one-shot recurring bot runs)
status: completed
type: feature
priority: normal
created_at: 2026-12-30T18:27:47Z
updated_at: 2026-12-30T20:10:18Z
---

Implement scheduled tasks per docs/plans/scheduled-tasks.md:

- [x] Phase 1: Schema (0017_schedules.sql), pure cron/schedule domain, store seam, and bot/project delete guards
- [x] Phase 2: schedule_registry actor, thread integration, boot wiring, and offline actor tests
- [x] Phase 3: Settings -> Schedules UI, sidebar badge/filter, and offline UI tests

## Summary of Changes

Implemented all three phases of `docs/plans/scheduled-tasks.md`:

- **Phase 1 (Schema, domain, store & delete guards):** Added `sql/migrations/0017_schedules.sql` (`schedule`, `schedule_run`, `thread.schedule_id`), excluded scheduled threads from boot never-used pruning, generated squirrel queries, extended `store`/`persist`/`store_mock`, implemented pure `nexus/schedule` (5-field cron parser/matcher with DOM/DOW OR rule, DST-aware `next_fire` behind `TzResolver`, validation, title formatting), reserved `"schedule"` in `nexus/bot`, and added schedule-reference delete guards to `bot_registry` and `project_registry` (with transactional `FOR UPDATE` / `FOR SHARE` project row locks).
- **Phase 2 (`schedule_registry` actor, thread integration & boot wiring):** Added `schedule_id` provenance across `thread`/`thread_registry`/`thread_create` (skipping `arm_utility` on scheduled threads), added scheduler env vars in `config`, implemented `nexus/schedule_registry` (CRUD, single-timer dispatch, boot reconciliation for stale running runs + overdue cron skip + one-shot grace/missed, per-schedule overlap skip, global concurrency cap + FIFO queue, persistent-thread reuse/recreation, run watchers with `author = Some("schedule")`, consecutive-failure auto-pause, per-run auto-archive retention), and wired it into `boot.gleam`.
- **Phase 3 (UI):** Added `SettingsTab.SchedulesTab` via `nexus/ui/settings_schedules.gleam` (list, create/edit form with live 3-run cron preview, enable/disable, Run now, two-step delete, expandable run history with thread links), passed browser timezone from `page.gleam` through `ui/runtime.gleam` into `ui.Flags`, added sidebar `Scheduled` badge and `All / Manual / Scheduled` source filter, and rendered `author = Some("schedule")` turns with a scheduled-prompt badge.
