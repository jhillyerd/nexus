---
# nexus-025y
title: Replace Schedules Refresh button and polling with schedule_registry subscription
status: completed
type: feature
created_at: 2026-12-31T19:03:19Z
updated_at: 2026-12-31T19:03:19Z
---

Removed the manual Refresh button and 2s PollTick polling loop from Settings -> Schedules, replacing them with a process-monitored subscription to schedule_registry that refreshes both the schedule list and any expanded run history drawer on live state changes.

## Summary of Changes
- Added Subscribe/Unsubscribe/SubscriberCount with process.monitor DOWN pruning and change broadcasts in src/nexus/schedule_registry.gleam.
- Wired admin-gated schedule_events_effect via server_component.select in src/nexus/ui.gleam.
- Replaced PollTick and manual Refresh button with RegistryChanged handling in src/nexus/ui/settings_schedules.gleam and removed unused .schedule-sec-actions CSS in src/nexus/ui/page.gleam.
- Added unit tests in test/schedule_registry_test.gleam and test/schedule_ui_test.gleam; verified with gleam format --check, gleam test (1,471 passed), and OCR review.
