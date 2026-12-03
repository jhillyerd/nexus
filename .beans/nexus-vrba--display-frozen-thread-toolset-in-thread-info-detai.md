---
# nexus-vrba
title: Display frozen thread toolset in Thread Info Details
status: completed
type: task
priority: low
tags:
    - ui
created_at: 2026-12-03T01:30:00Z
updated_at: 2026-12-03T20:38:06Z
parent: nexus-y7m6
blocked_by:
    - nexus-yv21
---

Follow-up from UI Wave 5 (nexus-yv21 / F5): plumb frozen thread toolset names onto ThreadSummary (src/nexus/thread.gleam, thread_registry.gleam, store) and display them as read-only chips in Thread Info Details.

## Summary of Changes

- **Plumbed frozen toolset names onto `ThreadSummary`**: Added `toolset: List(String)` to `thread.ThreadSummary` (`src/nexus/thread.gleam`) and populated it across all four registry summary projections (`record_summary`, `summarise`, `meta_summary` from `record.spec.toolset.names`; `stored_summary_as` from `summary.toolset` entries without waking dormant threads) in `src/nexus/thread/thread_registry.gleam`. No store/SQL schema changes were required because `store.StoredSummary` already carried the persisted `thread_toolset` manifest.
- **Wire shape parity**: Added `"toolset"` to `web.thread_summary_json` (`src/nexus/web.gleam`).
- **Thread Info Details UI**: Added a read-only `Tools` row in `details_section` (`src/nexus/ui.gleam`) displaying frozen tool names as flat monospace `.tool-chip` spans inside `.info-tools` (rendered strictly as Lustre text nodes for hostile-text safety), or muted `None (chat only)` when empty. Added `#app .info-tools` and `#app .info-tools .tool-chip` styling in `src/nexus/ui/page.gleam` following `DESIGN.md` tokens and adaptive `color-mix` borders.
- **Tests**: Added coverage in `test/thread_registry_test.gleam`, `test/web_test.gleam`, and `test/ui_test.gleam` (1276 passed, 0 failures; `gleam format --check` and `gleam check` green).
