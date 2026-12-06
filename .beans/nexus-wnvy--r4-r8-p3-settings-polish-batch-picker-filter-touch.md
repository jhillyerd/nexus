---
# nexus-wnvy
title: 'R4-R8 (P3): Settings polish batch — picker filter, touch danger ink, confirm copy, key label, copy register'
status: todo
type: task
priority: low
created_at: 2026-12-05T23:59:58Z
updated_at: 2026-12-06T00:21:47Z
parent: nexus-fw8e
---

Findings R4-R8 (P3) from the post-Wave-7 re-critique (.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md), split out of parent nexus-fw8e. R9 was DROPPED (2026-12-05, maintainer: the single pending_op slot is fine).

## Checklist
- [ ] R4 (P3, H7): tool picker filter input (client-side hide, the chat .filter-box pattern) or collapsible per-source groups — the plugin/MCP-heavy picker is a 15rem scroll well with no filter.
- [ ] R5 (P3, H4): (hover: none) branch for .ctl.danger-quiet so touch devices see the danger ink at rest (DESIGN.md's hover-gating rule); on touch, Delete at rest is indistinguishable from Edit.
- [ ] R6 (P3, H9): referenced-provider confirm copy names the remedy ('Re-aim or delete those first.' — the RefsFailed branch already names one); an already-disabled referenced provider offers only 'Keep', no next step.
- [ ] R7 (P3, H4): edit-provider key label gains '(optional)' (its add sibling has it); trim the key fact to TWO carriers, not one — RETAIN a persistent hint explaining that a blank keeps the stored key and entered text replaces it, because the placeholder is transient (gone once text is entered) and the footer 'key set' only reports presence (cubic PR review #234). Drop the true duplication only.
- [ ] R8 (P3, H4/H8): copy register pass — name entities in every status notice (currently only create does), sentence-case standalone line states (beside Title-case button states), one chat-only phrase (currently phrased three ways).
