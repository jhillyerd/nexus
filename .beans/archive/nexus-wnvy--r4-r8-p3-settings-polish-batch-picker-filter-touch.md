---
# nexus-wnvy
title: 'R4-R8 (P3): Settings polish batch — picker filter, touch danger ink, confirm copy, key label, copy register'
status: completed
type: task
priority: low
created_at: 2026-12-05T23:59:58Z
updated_at: 2026-12-06T02:57:50Z
parent: nexus-fw8e
---

Findings R4-R8 (P3) from the post-Wave-7 re-critique (.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md), split out of parent nexus-fw8e. R9 was DROPPED (2026-12-05, maintainer: the single pending_op slot is fine).

## Checklist
- [x] R4 (P3, H7): tool picker filter input (client-side hide, the chat .filter-box pattern) or collapsible per-source groups — the plugin/MCP-heavy picker is a 15rem scroll well with no filter.
- [x] R5 (P3, H4): (hover: none) branch for .ctl.danger-quiet so touch devices see the danger ink at rest (DESIGN.md's hover-gating rule); on touch, Delete at rest is indistinguishable from Edit.
- [x] R6 (P3, H9): referenced-provider confirm copy names the remedy ('Re-aim or delete those first.' — the RefsFailed branch already names one); an already-disabled referenced provider offers only 'Keep', no next step.
- [x] R7 (P3, H4): edit-provider key label gains '(optional)' (its add sibling has it); trim the key fact to TWO carriers, not one — RETAIN a persistent hint explaining that a blank keeps the stored key and entered text replaces it, because the placeholder is transient (gone once text is entered) and the footer 'key set' only reports presence (cubic PR review #234). Drop the true duplication only.
- [x] R8 (P3, H4/H8): copy register pass — name entities in every status notice (currently only create does), sentence-case standalone line states (beside Title-case button states), one chat-only phrase (currently phrased three ways).


## Summary of Changes

- **R4**: Added a tool picker `.filter-box` input (`tool_picker_filter_row`) with a reusable `.filter-clear` button and `BotToolsFilterChanged`/`BotToolsFilterCleared` messages. Filtering matches tool name, title, description, and source label case-insensitively, omits empty source groups, renders an escaped empty state on zero matches, preserves `bot_tools_picked`, never bumps `dialog_dirty`, and prevents Enter inside `.tool-picker-filter` from accidentally submitting the dialog.
- **R5**: Added `@media (hover: none)` rule for `#app .ctl.danger-quiet` in `page.gleam` so touch devices see danger ink at rest.
- **R6**: Added explicit remedy copy to `RefsLoaded` referenced-provider delete confirms (`Re-aim or delete those first.` / singular / thread-only variants), giving both enabled and already-disabled referenced providers a clear next step.
- **R7**: Updated the edit-provider API key label to `API key (optional)` (matching Add), dropped the duplicated stored-key sentence from the transient placeholder (`Enter a new API key` / `Enter an API key`), and retained both persistent carriers (the `key-hint` `<small>` and the footer presence summary).
- **R8**: Named entities in all Settings status notices (`Provider "<name>" saved/updated/deleted.` and `Bot "<name>" saved/updated/deleted.`), sentence-cased standalone line states (`Loading…`, `Testing…`, `OK · …`, `Failed · …`, `Loading tool list…`, `Loading the model list…`, `Live suggestions: …`, etc.), and unified on hyphenated `chat-only` (`chat-only (no tools)` on bot cards, `blank = chat-only` in degraded placeholder).
- **Verification**: Added 5 offline unit tests in `test/ui_test.gleam` pinning R4–R8; `gleam format --check` clean, `gleam test` 1321 passed, 0 failures.
