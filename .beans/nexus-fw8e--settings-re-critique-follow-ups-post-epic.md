---
# nexus-fw8e
title: Settings re-critique follow-ups (post-epic)
status: todo
type: task
priority: normal
created_at: 2026-12-05T20:15:35Z
updated_at: 2026-12-05T20:15:39Z
parent: nexus-2znt
---

Findings R1-R9 from the post-Wave-7 dual-agent re-critique (2026-12-05, snapshot: .impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md). The Settings epic (nexus-2znt) is closed; these are post-epic polish/recovery items, none blocking #233.

## Checklist
- [ ] R1 (P1): failed first load — add Retry to #settings-alert for load failures and render a failed-settled section state (tri-state seen flags) instead of the false 'No providers yet' copy
- [ ] R2 (P2): make F6's meta hierarchy actually RENDER — key the custom prompt excerpt (mono 'prompt:' label or '>') and truly dim the defaults line (color-mix toward card bg); .provider-sub and .provider-sub.muted compute identically today
- [ ] R3 (P2): give discard_confirm_strip its chrome — .danger (or first-child rule) on Discard, and add .discard-confirm to inline_focus_js's safe-action selector
- [ ] R4 (P3): tool picker filter input (client-side hide, the chat .filter-box pattern) or collapsible per-source groups
- [ ] R5 (P3): (hover: none) branch for .ctl.danger-quiet so touch devices see the danger ink at rest
- [ ] R6 (P3): referenced-provider confirm copy names the remedy ('Re-aim or delete those first.'); disabled+referenced arm needs a next step beyond Keep
- [ ] R7 (P3): edit-provider key label gains '(optional)'; drop the redundant key-hint small (placeholder + footer carry it)
- [ ] R8 (P3): copy register pass — name entities in every status notice, sentence-case standalone line states, one chat-only phrase
- [ ] R9 (P3): title on Save/Add while busy on an unrelated op ('Waiting for another change to finish…')

## Open questions for the maintainer
1. Edit marks Name/Model '(required)' but blank silently keeps stored (PATCH) while Add refuses — intentional?
2. Card hides workspace defaults entirely; dialog footer always prints 'isolated offline' — which side moves?
3. Concurrent-ops slot still planned, or should the UI say so (R9) and stop disabling unrelated rows' Save/Delete?
