---
# nexus-95ta
title: 'Settings Wave 6: Dialog safety, combobox recovery, and confirm honesty'
status: in-progress
type: task
priority: high
tags:
    - ui
    - settings
    - wave-6
created_at: 2026-12-05T07:40:57Z
updated_at: 2026-12-05T18:20:57Z
parent: nexus-2znt
---

Close the interaction-safety findings from the post-Wave-5 re-critique (2026-12-05, 30/40 Good — snapshot at `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave5.md`): silent input discard (`F1` P1), phantom combobox chevron + no retry (`F3` P2), failed-submit focus (`F4` P2), and the doomed delete confirm (`F5` P2). Re-critique after.

## Checklist
- [x] `F1`: track dialog dirtiness (any input/change bumps a flag); when dirty, Esc/✕/backdrop/rail-tab-switch arm a one-step inline confirm (a tab switch runs `stand_down_forms` and discards the same input — the same-tab re-click stays a no-op) ("Discard changes? [Discard] [Keep editing]") — Cancel stays unconditional (conventional); at minimum keep per-dialog drafts keyed by the existing generation counters
- [x] `F3`: chevron-less combo variant when the model list is failed/empty (`AliasFailed` — the field still advertises a dropdown that will never open); add a `Retry` action to the hint that re-scopes the provider to re-fetch, and surface the failure reason
- [x] `F4`: on a field-scoped failure, move focus to the offending input (reuse the `data-dialog-autofocus` machinery; screen readers get no announcement today)
- [x] `F5`: when the provider is referenced (bots pin it AND/OR threads freeze it — both `bot_provider_id_fkey` and `thread_provider_id_fkey` are RESTRICT, so either alone makes the delete deterministically 409), restructure the confirm — primary action becomes "Disable instead" (the refusal copy already recommends it), delete demoted or withheld until unreferenced; the 409 stays as backstop
- [x] Re-run `gleam test` (1305 passed) and the e2e browser suite (31 passed); the Impeccable re-critique of the touched flows stays open until after PR review

## Summary of Changes

As-built (`feat(ui): Settings Wave 6 — dialog safety, combobox recovery, and honest delete confirms`):

- **F1 (silent discard):** `dialog_dirty` bumps on every input/change inside an open dialog (`touched_input()` on every text-like field — a zero-payload `decode.success` decoder, values stay uncontrolled); the first close attempt (Esc/✕/backdrop arrive as the same close toggle; rail tab switch) arms a one-step inline `discard-confirm` strip rendered between the dialog's header and form (`role=alert` + "Discard changes? [Discard] [Keep editing]"). The armed intent is stored (`DiscardClose(Msg)` / `DiscardSwitchTab(tab)`) and replayed on "Discard" or the second Esc/✕/backdrop (Esc-Esc discards deterministically). Footer Cancel is a NEW unconditional message (`AddCancelled` / `EditCancelled` / `BotAddCancelled` / `BotEditCancelled`) — the conventional deliberate discard. Same-row close only: opening another row's editor while dirty proceeds like Cancel.
- **F3 (phantom combobox):** `AliasFailed(reason)` now carries the registry's fixed public text; a failed or empty alias scope drops the dropdown affordance (`combo combo-plain` — chevron-less CSS — and no combobox ARIA/aria-controls), the hint names the reason, and a `Retry` action refetches the scoped provider bypassing the failed cache entry. A settled EMPTY list is a success: no Retry, still chevron-less.
- **F4 (failed-submit focus):** `dialog_js` gains an `aria-invalid` MutationObserver (attribute-filtered — settled errors never re-fire it) that moves focus to the newly-invalid field inside the open dialog when a failed submit marks it; the field's `role=alert` error + `aria-describedby` make the landing self-announcing.
- **F5 (doomed delete confirm):** `provider_registry.references/1` answers the same (threads, bots) COUNTs the 409 guard runs; arming the provider delete confirm fires the ask and the confirm restructures — while referenced the copy names the precise counts ("…1 thread and 1 bot pin it, so deleting it now is refused."), `Delete forever` is WITHHELD, and "Disable instead" (the 409 copy's advice) is the primary (already-disabled referenced providers offer only Keep). Unreferenced keeps the guarded delete; a failed ask falls back to it too (the 409 stays the API/backstop). Disable-instead rides the ordinary toggle and closes the confirm when it lands for the confirmed provider. A confirmed in-flight delete keeps rendering its own busy "Deleting…" button.
- Tests: `ui_test` wave-6 guard/discard/replay + confirm-honesty + disabled-referenced + registry references ask; `web_test` page contract (F4 observer, F3/F1/F5 CSS); e2e `browser.spec.mjs` guard-rail flow restructured to Disable-instead (the UI no longer walks the user into the 409) and pins the F4 focus move. `gleam test` 1305 passed; `node e2e/browser.spec.mjs` 31 passed, 0 failed.
