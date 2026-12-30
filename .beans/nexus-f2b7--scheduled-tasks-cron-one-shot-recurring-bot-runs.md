---
# nexus-f2b7
title: Scheduled tasks (cron & one-shot recurring bot runs)
status: todo
type: feature
priority: normal
created_at: 2026-12-30T18:27:47Z
updated_at: 2026-12-30T18:46:35Z
---

Implement scheduled tasks per docs/plans/scheduled-tasks.md:

- [ ] Phase 1: Schema (0015_schedules.sql), pure cron/schedule domain, store seam, and bot/project delete guards
- [ ] Phase 2: schedule_registry actor, thread integration, boot wiring, and offline actor tests
- [ ] Phase 3: Settings -> Schedules UI, sidebar badge/filter, and offline UI tests
