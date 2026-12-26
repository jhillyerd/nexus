---
# nexus-443d
title: 'Projects Phase 4: Lustre UI (Sidebar, Compose-New, Settings)'
status: completed
type: feature
priority: normal
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-26T19:25:53Z
parent: nexus-ul0u
blocked_by:
    - nexus-oo1t
---

Implement docs/plans/projects.md Phase 4: Settings -> Projects tab (create/edit/archive/restore/delete with read-only + workspace warning), sidebar project filter/switcher and thread badges, compose-new project picker, read-only archived thread UX (hide Restore), offline UI tests, and AGENTS.md invariants.



## Summary of Changes
- Wired `project_registry` through `boot`, `web`, and `ui/runtime` into `ui.Flags`.
- Added Settings → Projects tab (`ui/settings.gleam`) with create (auto-suggested immutable slug), edit (name + brief), archive/restore, and two-step delete confirmation using `.confirm-delete` + `keep_button`.
- Added sidebar project filter (`All projects`, `No project`, or specific project), thread row and chat header project badges, and compose-new project picker defaulting to the active sidebar filter while preserving explicit picks.
- Hid Restore and rendered `Read-only (project deleted)` on `read_only` archived threads in both sidebar rows and `#archived-bar`.
- Added offline UI tests in `test/ui_test.gleam`, documented Projects invariants in `AGENTS.md`, and archived `docs/plans/completed/projects.md`.
