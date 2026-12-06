---
# nexus-5sut
title: 'R1 (P1): Settings failed-first-load honesty — banner Retry and failed-settled sections'
status: completed
type: task
priority: high
created_at: 2026-12-05T23:59:48Z
updated_at: 2026-12-06T00:26:24Z
parent: nexus-fw8e
---

Finding R1 (P1, H9/H1) from the post-Wave-7 re-critique (.impeccable/critique/src-nexus-ui-settings-gleam/2026-12-05-wave7-recritique.md), split out of parent nexus-fw8e.

A failed first provider/bot load settled the sections into the false-empty 'No providers yet / No bots yet' copy — a claim the UI cannot make after a load failure — and the #settings-alert banner was text + dismiss only (the chat's load-failure alert cards had Retry; Settings did not).

- [x] Retry on #settings-alert for load failures (could not load providers/bots: prefixes)
- [x] Tri-state seen flags (Loading/Loaded/LoadFailed) with a failed-settled section state instead of the false-empty copy
- [x] Recovery survives banner dismissal (each section carries its own Retry)

## Summary of Changes

Commit 1a5310f on t3/ui-open-tasks (2026-12-05):

- ui_settings.LoadSeen (Loading/Loaded/LoadFailed) replaces the two seen Bools on the shell Model; init = Loading, ProvidersLoaded/BotsLoaded -> Loaded, *Failed -> LoadFailed in BOTH view arms. The F11 first-load semantics are preserved exactly: the auto-open rule and the enabled-to-none transition detector now match Loading where they matched False.
- Banner Retry: load_retry_for keys off the could-not-load prefixes — the same discriminators clear_surface_error uses, so banner and shell cleanup agree on what a load failure is. Mutation failures stay text-only (their remedy is re-running the operation).
- Failed-settled sections: load_failed_row reuses the .settings-empty-row + .open-settings-btn language of the no-providers dependency row. Each section's Retry survives banner dismissal (dismissal clears settings_error only). A failed REFRESH keeps stale cards — the banner explains the refresh failure; stale data beats no data.
- Retry wiring: LoadRetryProviders/LoadRetryBots are intercepted in the shell's Settings(msg) arm BEFORE delegation — the effects, seen flags, and banner are shell state. Retry resets the flag to Loading and drops the matching surface banner; the retry outcome re-arms both. ui_settings.update has exhaustiveness no-op arms.
- CSS: one new 44px touch-target rule for #settings-alert-retry/#retry-providers-load/#retry-bots-load (kept OUT of the pinned Wave 3/6 selector lists).
- Tests: 3 new ui_test pins (provider-failure full cycle incl. dismissal resilience; bots arm; retry scoping + both-failed provider lead). gleam test 1315 passed; e2e browser.spec.mjs 31 passed.

## OCR review (2026-12-05, commit 1a5310f)

2 medium findings, both fixed in commit 22ebd05:
- [x] Duplicate id: the Bots tab's copy of the provider-failed row reused retry-providers-load (view keeps both sections mounted; DOM order resolved getElementById to the hidden copy). Now retry-providers-load-bots, same touch-target rule, pinned in ui_test.
- [x] Prefix drift: the could-not-load prefixes were hardcoded in 3 places (construction, banner Retry match, clear_surface_error/replace_alert). Now ui_settings.load_providers_error_prefix/load_bots_error_prefix.

gleam test 1315 passed; e2e browser.spec.mjs 31 passed.

## Cubic PR review round (#234, 2026-12-06, commit 426fb5f)

All 8 findings verified valid and fixed:
- [x] Retrying state added to LoadSeen: retries (Settings banner/section rows AND the chat alert cards) can no longer re-fire the auto-open rule or the enabled-to-none note (first-load rules match Loading alone)
- [x] Failed REFRESH with stale cards keeps a section-level retry strip (recovery survives banner dismissal in the stale state too)
- [x] Both retry tests gained failed-outcome branches; new stale-strip pin. gleam test 1316 passed; e2e browser.spec.mjs 31 passed. All 8 cubic threads replied + resolved.
