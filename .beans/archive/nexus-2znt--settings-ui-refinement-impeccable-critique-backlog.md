---
# nexus-2znt
title: Settings UI refinement (Impeccable critique backlog)
status: completed
type: epic
priority: high
tags:
    - ui
    - settings
    - impeccable
created_at: 2026-12-04T06:46:36Z
updated_at: 2026-12-05T20:07:20Z
---

Structured Settings UI refinement plan derived from our dual-agent Impeccable critique of `src/nexus/ui/settings.gleam` (**21/40**, 28 findings `F1`–`F28`: 0 P0, 9 P1, 14 P2, 5 P3).

## Architectural Direction
- Move Add/Edit Bot and Add/Edit Provider out of inline card accordions into the shell's `<dialog open>` pattern (sticky header, scrollable body, sticky Save/Cancel footer).
- Give the Bot dialog a horizontal ARIA `tablist` (`General` · `Tools` · `Workspace`) with all tab panels kept mounted inside one `<form>` via `attr.hidden` so future `Skills`, `MCP`, and `Plugins` tabs drop in cleanly without breaking Lustre form submission.
- Reuse existing `dialog_js()` Tab-trap, Escape dismiss, and focus restoration.

## Waves
1. **Wave 1** — Tabbed Bot & Provider `<dialog open>` editors (`F1`, `F6`, `F23`, dialog `F11`)
2. **Wave 2** — Form hardening, pending/status feedback, and offline safety (`F2`, `F5`, `F7`, `F11`)
3. **Wave 3** — Custom tools safety, visible labels, and copy clarity (`F3`, `F9`, `F12`, `F16`, `F17`, `F20`, `F24`)
4. **Wave 4** — Focus contrast, labeled row ARIA, and touch/target floor (`F4`, `F13`, `F18`, `F21`, `F25`, `F27`)
5. **Wave 5** — Typography scale, layout alignment, and final polish + re-critique (`F8`, `F10`, `F14`, `F15`, `F19`, `F22`, `F23`, `F26`, `F28`)

## Progress

- Waves 1–6 shipped (PRs #227–#232 merged).
- Wave 7 (nexus-dzfv) completed: card meta hierarchy + the P3 polish batch — all 12 findings from the post-Wave-5 critique closed (see the wave bean's as-built summary and `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7.md`).
- Epic CLOSED 2026-12-05 (waves 1–7 shipped, #227–#233). The deferred dual-agent re-critique of the Wave 6+7 touched flows runs as the closing ritual; any P1/P2 it surfaces become follow-up beans outside this epic.
