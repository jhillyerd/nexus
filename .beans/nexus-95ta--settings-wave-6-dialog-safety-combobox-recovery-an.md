---
# nexus-95ta
title: 'Settings Wave 6: Dialog safety, combobox recovery, and confirm honesty'
status: todo
type: task
priority: high
tags:
    - ui
    - settings
    - wave-6
created_at: 2026-12-05T07:40:57Z
updated_at: 2026-12-05T07:40:57Z
parent: nexus-2znt
---

Close the interaction-safety findings from the post-Wave-5 re-critique (2026-12-05, 30/40 Good — snapshot at `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave5.md`): silent input discard (`F1` P1), phantom combobox chevron + no retry (`F3` P2), failed-submit focus (`F4` P2), and the doomed delete confirm (`F5` P2). Re-critique after.

## Checklist
- [ ] `F1`: track dialog dirtiness (any input/change bumps a flag); when dirty, Esc/✕/backdrop/rail-tab-switch arm a one-step inline confirm (a tab switch runs `stand_down_forms` and discards the same input — the same-tab re-click stays a no-op) ("Discard changes? [Discard] [Keep editing]") — Cancel stays unconditional (conventional); at minimum keep per-dialog drafts keyed by the existing generation counters
- [ ] `F3`: chevron-less combo variant when the model list is failed/empty (`AliasFailed` — the field still advertises a dropdown that will never open); add a `Retry` action to the hint that re-scopes the provider to re-fetch, and surface the failure reason
- [ ] `F4`: on a field-scoped failure, move focus to the offending input (reuse the `data-dialog-autofocus` machinery; screen readers get no announcement today)
- [ ] `F5`: when the provider is referenced (bots pin it AND/OR threads freeze it — both `bot_provider_id_fkey` and `thread_provider_id_fkey` are RESTRICT, so either alone makes the delete deterministically 409), restructure the confirm — primary action becomes "Disable instead" (the refusal copy already recommends it), delete demoted or withheld until unreferenced; the 409 stays as backstop
- [ ] Re-run `gleam test` and the Impeccable critique on the touched flows
