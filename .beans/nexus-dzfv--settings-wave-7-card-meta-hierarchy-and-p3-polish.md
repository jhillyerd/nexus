---
# nexus-dzfv
title: 'Settings Wave 7: Card meta hierarchy and P3 polish batch'
status: completed
type: task
priority: normal
tags:
    - ui
    - settings
    - wave-7
created_at: 2026-12-05T07:41:05Z
updated_at: 2026-12-05T19:57:41Z
parent: nexus-2znt
blocked_by:
    - nexus-95ta
---

Close the remaining post-Wave-5 critique findings (2026-12-05 snapshot: `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave5.md`): bot-card meta hierarchy (`F6`/`F6b` P2) and the P3 polish batch (`F2`, `F7`–`F15`). Two design questions to settle before the affected items (from the critique's provocative questions): should Delete move inside Edit's footer danger zone (`F6b` depends on it), and is "default tools" the right name for a living set (`F2`'s naming)? Re-critique after.

## Checklist
- [x] `F6`: collapse uncustomized defaults into one dimmer line ("default prompt · default tools"); render overrides at full weight (chips, prompt excerpt, badges) so a customized bot visually differs from a stock one
- [x] `F6b`: chrome the row Delete down to ink until hover/focus (`.danger-quiet`, keep `.danger` on the confirm itself). Placement decision: Delete KEEPS its row placement — inside the Edit footer it would sit beside Save/Cancel and drag into the F1 dirty-guard's close semantics
- [x] `F2`: Custom OFF renders a collapsed `<details>` preview of the catalog's default names (inert chips; failed/empty catalog named); previewing mutates nothing. Naming decision: "default tools" stays the compact term for row/summary; the form's hint now spells out the living semantics ("Follows this deployment's defaults … auto-including ones added later")
- [x] `F7`: provider add/edit dialogs gain a mono footer summary (key state · base URL) matching the bot dialogs' — seeded from the stored row on Edit, live-tracked while typing; only the key's PRESENCE rides up, never the value
- [x] `F8`: Workspace tab carries a state badge (offline/proxy/host, warn-styled for host) like the Tools tab's
- [x] `F9`: required fields get a muted "(required)" marker inside the label (provider name/base URL, bot name/model) — the ARIA half landed in Wave 5
- [x] `F10`: humanized both strings at the fixed-public-text source (`bot.describe(InvalidName)` → "Bot name can't be blank (must be non-empty after trimming)"; `provider_registry.describe_stream_error` Transport → "couldn't reach the provider to fetch its model list (transport error)")
- [x] `F11`: render "loading…" until the first Providers/Bots load settles (`providers_seen`/`bots_seen` ride into `view` from the parent); empty copy only after a settled empty list (no flash-of-empty)
- [x] `F12`: resolved as explicitly irreversible — both delete confirms now say "This can't be undone." and NO undo affordance was added (deletion removes the bot row, the FK scrubs provenance, a shared workspace can be cleaned up — the archive-undo banner shape cannot restore that). Restore-from-frozen-data remains a possible future bean
- [x] `F13`: compact dialog footer summary under 560px (bots: minus the provider name; providers: key state only) — a second `.settings-pop-summary-compact` span, CSS display-toggled
- [x] `F14`: Tests fully independent and parallel (per-provider state slots, own-row interlocks kept); Edit on unrelated rows stays usable during an op. AS-BUILT DELTA: arming controls (Enable/Disable, Delete, DM-gate, Add/Save) stay globally serialized — the single `pending_op` slot silently drops concurrent arms, so disabling them is the honest UI; a concurrent-ops slot is a follow-up bean candidate
- [x] `F15`: `.bot-pop .settings-pop-body` min-height scoped to the General panel via a `data-tab` attribute on the dialog card — the Tools/Workspace panels size to content
- [x] Re-run `gleam test` (1312 passed) and the Impeccable detector (0 anti-patterns; 5 advisories all pre-existing Wave 5/6 CSS); snapshot at `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7.md`. The dual-agent re-critique of the touched flows stays open until after PR review (Wave 6 precedent)

## Summary of Changes

As-built (`feat(ui): Settings Wave 7 — card meta hierarchy, dialog summaries, and the P3 polish batch`):

- **F6/F6b:** `bot_meta_lines` collapses a stock bot's defaults into one dim "default prompt · default tools" line; overrides (prompt excerpt, tool chips, explicit chat-only) render at full weight. Row Delete triggers use `.ctl.danger-quiet` (ink until hover/focus; the confirm keeps `.danger`) — and the inline focus-return JS in `page.gleam` gained the `.danger-quiet` selector so confirm focus restoration still lands on the row's Delete.
- **F2:** Custom-tools OFF keeps the switch simple and adds the collapsed `<details class="tool-defaults-preview">` (default set as inert chips; failed catalog explains; loading named); the hint now leads with "Follows this deployment's defaults".
- **F7/F13:** provider dialogs render the bot-style mono footer summary ("key set · https://…" / "keyless · no base URL yet"), live-tracked via `ProviderUrlTouched`/`ProviderKeyTouched` (presence-only for the key); bot dialogs render a compact twin; under 560px CSS swaps full for compact.
- **F8:** the Workspace tab carries the resolved tier badge (offline/proxy/host) via the draft-resolved net, warn-styled for host (`.dlg-tab-count.warn`).
- **F9:** muted "(required)" markers inside the four required labels.
- **F10:** humanized `bot.describe(InvalidName)` and `describe_stream_error` Transport text at the source; both pinned. (Post-review: `InvalidModel` matched the same humanized shape, and the Transport diagnostic rides a colon instead of parentheses so the alias hint's own parens never nest.)
- **F11:** `providers_seen`/`bots_seen` (new `bots_seen` on `ui.Model`) gate both sections' empty states behind a settled load — "loading…" before that.
- **F12:** both delete confirms say "This can't be undone."; no undo affordance.
- **F14:** per-provider `models` dict — parallel Tests, per-row status, late replies settle per id; Edit enabled on unrelated rows during an op; owning-row interlocks kept.
- **F15:** dialog card `data-tab` scopes the body min-height to the General panel (22rem, 16rem under 900px).
- Tests: 6 new wave-7 pins in `ui_test` + updated pins (models dict, error copy, labels, danger-quiet, empty states, Test-enabled-during-ops); `bot_registry_test` pins the humanized InvalidName text. `gleam test` 1312 passed; `node e2e/browser.spec.mjs` 31 passed, 0 failed; impeccable detect 0 anti-patterns.

- **F7 (post-review):** the stored-key fact seeds separately from the field's emptiness (`provider_key_stored` + `provider_key_field_has_text`), so a CLEARED replacement field keeps "key set" for a keyed provider — blank keeps stored; never a false "keyless" (cubic PR review).
