---
# nexus-dzfv
title: 'Settings Wave 7: Card meta hierarchy and P3 polish batch'
status: todo
type: task
priority: normal
tags:
    - ui
    - settings
    - wave-7
created_at: 2026-12-05T07:41:05Z
updated_at: 2026-12-05T07:41:05Z
parent: nexus-2znt
blocked_by:
    - nexus-95ta
---

Close the remaining post-Wave-5 critique findings (2026-12-05 snapshot: `.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave5.md`): bot-card meta hierarchy (`F6`/`F6b` P2) and the P3 polish batch (`F2`, `F7`–`F15`). Two design questions to settle before the affected items (from the critique's provocative questions): should Delete move inside Edit's footer danger zone (`F6b` depends on it), and is "default tools" the right name for a living set (`F2`'s naming)? Re-critique after.

## Checklist
- [ ] `F6`: collapse uncustomized defaults into one dimmer line ("default prompt · default tools"); render overrides at full weight (chips, prompt excerpt, badges) so a customized bot visually differs from a stock one
- [ ] `F6b`: chrome the row Delete down to ink until hover/focus (keep `.danger` on the confirm itself) — pending the delete-placement decision
- [ ] `F2`: Custom OFF renders a collapsed `<details>` preview of the catalog's default names (`catalog_default_names` already exists for the form); previewing mutates nothing; consider the "Follow deployment defaults · auto-includes new tools" framing
- [ ] `F7`: provider add/edit dialogs gain a mono footer summary (key state · base URL) matching the bot dialogs'
- [ ] `F8`: Workspace tab carries a state badge (offline/proxy/host, warn-styled for host) like the Tools tab's
- [ ] `F9`: required fields get a visual marker ("(required)" or `*`) — the ARIA half landed in Wave 5
- [ ] `F10`: humanize two error strings ("Bot name can't be blank." / "couldn't reach the provider — couldn't fetch its model list (transport error)") — keep the diagnostic, lead with the human phrasing
- [ ] `F11`: render "loading…" until the first Providers/Bots load settles; empty copy only after a settled empty list (no flash-of-empty)
- [ ] `F12`: delete undo needs a reversible-delete contract FIRST — deletion removes the bot row, scrubs `thread.bot_id` provenance (SET NULL), and can tombstone its shared workspace, so the chat `archive-undo` banner shape alone cannot restore state; either implement restore-from-frozen-data (re-mint the bot from a captured snapshot) or keep deletion explicitly irreversible and drop the undo affordance from this wave
- [ ] `F13`: keep a compact dialog footer summary under 560px (drop the provider name, keep "default tools · isolated host")
- [ ] `F14`: disable only the busy row's controls during its own op; independent rows may Test in parallel (keep the never-Test-a-row-being-deleted/edited interlock)
- [ ] `F15`: make `.bot-pop .settings-pop-body` min-height state-dependent — keep it for the General panel (tallest common case), drop it when the Tools tab is folded so the dead well actually closes (`F2`'s preview fills it usefully meanwhile)
- [ ] Re-run `gleam test` and the Impeccable critique
