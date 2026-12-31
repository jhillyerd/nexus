---
# nexus-vmir
title: Scheduled run thread missing from sidebar until page refresh
status: completed
type: bug
priority: normal
created_at: 2026-12-31T18:39:32Z
updated_at: 2026-12-31T18:44:53Z
---

After creating a schedule, clicking Run now, and clicking 'Open thread <id>' in the schedule run history, the UI navigates to the thread, but the thread does not appear in the sidebar thread list until the page is refreshed.

- [x] Investigate how sidebar thread list updates and how scheduled threads are created/opened
- [x] Implement fix so scheduled run threads appear in the sidebar without a page refresh
- [x] Add regression tests and verify with gleam test and gleam format

## Summary of Changes

- Updated the `Settings(ui_settings.SchedulesMsg(...))` `Some(tid)` (`OpenThreadClicked`) exit path in `src/nexus/ui.gleam` to refresh the sidebar thread list (`threads_effect`) and supporting catalogs (`providers_effect`, `bots_effect`, `projects_effect`), reset settings exit flags, and bump `threads_gen` so stale pre-click refreshes cannot race and drop the newly opened scheduled thread.
- Added regression tests in `test/ui_test.gleam` (`schedule_open_thread_refreshes_sidebar_without_reload_test` and `schedule_open_thread_bumps_threads_gen_against_stale_refresh_test`).
- Verified with `gleam format --check src test` and `gleam test` (1472 passed, 0 failures).
