---
# nexus-fw8e
title: Settings re-critique follow-ups (post-epic)
status: in-progress
type: task
priority: normal
created_at: 2026-12-05T20:15:35Z
updated_at: 2026-12-05T23:50:50Z
parent: nexus-2znt
---

Findings R1-R9 from the post-Wave-7 dual-agent re-critique (2026-12-05, snapshot: .impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md). The Settings epic (nexus-2znt) is closed; these are post-epic polish/recovery items, none blocking #233.

## Checklist
- [x] R1 (P1): DONE (2026-12-05) — tri-state LoadSeen (Loading/Loaded/LoadFailed) on both lists; #settings-alert renders a Retry for load failures (could not load providers/bots: prefixes, the same ones clear_surface_error matches); failed-settled section rows ('Providers/Bots could not be loaded.' + own Retry in the .settings-empty-row shape) so recovery survives banner dismissal
- [ ] R2 (P2): make F6's meta hierarchy actually RENDER — key the custom prompt excerpt (mono 'prompt:' label or '>') and truly dim the defaults line (color-mix toward card bg); .provider-sub and .provider-sub.muted compute identically today
- [ ] R3 (P2): give discard_confirm_strip its chrome — .danger (or first-child rule) on Discard, and add .discard-confirm to inline_focus_js's safe-action selector
- [ ] R4 (P3): tool picker filter input (client-side hide, the chat .filter-box pattern) or collapsible per-source groups
- [ ] R5 (P3): (hover: none) branch for .ctl.danger-quiet so touch devices see the danger ink at rest
- [ ] R6 (P3): referenced-provider confirm copy names the remedy ('Re-aim or delete those first.'); disabled+referenced arm needs a next step beyond Keep
- [ ] R7 (P3): edit-provider key label gains '(optional)'; drop the redundant key-hint small (placeholder + footer carry it)
- [ ] R8 (P3): copy register pass — name entities in every status notice, sentence-case standalone line states, one chat-only phrase
- [x] R9 (P3): DROPPED (2026-12-05) — maintainer: the single pending_op slot is fine, these edits settle near-instantly in practice, so the concurrent-ops slot and the waiting title are both unnecessary

## Open questions for the maintainer
1. Edit marks Name/Model '(required)' but blank silently keeps stored (PATCH) while Add refuses — intentional?
2. Card hides workspace defaults entirely; dialog footer always prints 'isolated offline' — which side moves?
3. Concurrent-ops slot still planned, or should the UI say so (R9) and stop disabling unrelated rows' Save/Delete?

## Q1 decided + implemented (2026-12-05)

Maintainer: 'edit should refuse unless it's a password type field.' Implemented on #233: EditSubmitted/BotEditSubmitted now REFUSE blank required fields locally — provider Name/Base URL and bot Name/Model keep the editor open with the field's fixed humanized error (matching Add's contract) instead of a silent keep-stored PATCH. The PASSWORD field is the exception by construction: a blank api_key keeps the stored key (write-only, §12). provider.describe(InvalidName/InvalidBaseUrl) humanized to the bots' F10 shape so create and edit refuse with the same voice. The old all-blank no-op close is gone (blank name now refuses). Tests: refusal pins for both dialogs, generation-key sequence updated, registry-text pins updated; gleam test 1312 passed, e2e 31 passed.

## Q2 clarified (awaiting maintainer call)

The question, restated plainly: a bot card HIDES workspace info entirely when it's at the defaults (per-thread + offline), but the dialog footer ALWAYS shows 'isolated offline' even at defaults. So the two surfaces disagree about whether defaults are worth displaying — the card says 'defaults are invisible', the footer says 'always show the resolved state'. (Prompt/tools defaults sit in between: the card shows one dim collapsed line.) Recommendation: keep today's behavior — cards stay quiet on workspace defaults (minimalist), the footer always shows the live selection (it's a form preview, and the state badge carries the host warning). Say the word if you'd rather the card show a dim workspace line too, or the footer hide defaults.

Q3 (concurrent-ops slot) remains open.

## Q2 resolved (2026-12-05)

Maintainer agreed with the recommendation: keep today's behavior — cards stay quiet about default workspace; the dialog footer always shows the resolved state ('isolated offline'). No change. The question is closed.

## Q3 resolved (2026-12-05)

Maintainer: 'single slot is fine, these edits are instantaneous in practice.' Keep the single pending_op slot — no concurrent-ops work, and R9's waiting title is dropped as unnecessary. The global serialization stays as-is; the never-silent rule is satisfied by the short settle window.

## R1 as-built (2026-12-05)

- `ui_settings.LoadSeen` (Loading/Loaded/LoadFailed) replaces the two seen Bools on the shell Model; init = Loading, ProvidersLoaded/BotsLoaded → Loaded, *Failed → LoadFailed in BOTH view arms. The F11 first-load semantics are preserved exactly: the auto-open rule and the enabled-to-none transition detector now match `Loading` where they matched `False`.
- Banner Retry: `load_retry_for` keys off the could-not-load prefixes — the same discriminators `clear_surface_error` uses, so banner and shell cleanup agree on what a load failure is. Mutation failures stay text-only (their remedy is re-running the operation).
- Failed-settled sections: `load_failed_row` reuses the `.settings-empty-row` + `.open-settings-btn` language of the no-providers dependency row. Each section's Retry survives banner dismissal (dismissal clears settings_error only). A failed REFRESH keeps stale cards — the banner explains the refresh failure; stale data beats no data.
- Retry wiring: `LoadRetryProviders`/`LoadRetryBots` are intercepted in the shell's Settings(msg) arm BEFORE delegation — the effects, seen flags, and banner are shell state. Retry resets the flag to Loading and drops the matching surface banner; the retry outcome re-arms both. `ui_settings.update` has exhaustiveness no-op arms.
- CSS: one new 44px touch-target rule for #settings-alert-retry/#retry-providers-load/#retry-bots-load (kept OUT of the pinned Wave 3/6 selector lists).
- Tests: 3 new ui_test pins (provider-failure full cycle incl. dismissal resilience; bots arm; retry scoping + both-failed provider lead). gleam test 1315 passed; e2e browser.spec.mjs 31 passed.
