---
# nexus-1gdz
title: Settings UI re-critique P0/P1 fixes (F1-F6, F9, F10)
status: completed
type: task
priority: high
created_at: 2026-12-19T16:56:16Z
updated_at: 2026-12-19T17:15:39Z
---

Implement P0/P1 findings (plus F9 and F10) from the Settings UI re-critique (2026-12-19T05-56-20Z__src-nexus-ui-settings-gleam.md).

## Checklist
- [x] F1 (P0): Fix MCP OAuth Connect/Reconnect gray-on-blue contrast and focus-visible in page.gleam
- [x] F2/F10 (P1): Unify Users Delete & API Key Revoke confirmations to .confirm-delete, add .api-key-row to inline_focus_js, add PendingOp busy states (DeletingUser, RevokingApiKey, UpdatingUserRole)
- [x] F3 (P1): Unify Users & Account errors into #settings-alert (suppressing when user_add_editor shows inline errors)
- [x] F4 (P1): Add .badge.err for Errored(_) plugin/MCP rows, .badge.off for disabled users & expired API keys, standardize Add CTAs
- [x] F5 (P1): Render API key & MCP OAuth timestamps with <time class="ts"> via timestamps_js
- [x] F6/F10 (P1/P2): Admin password autocomplete attributes, separate Sign out from Sign out other sessions, primary submit styling on #account-pw-submit and #api-key-create-submit
- [x] F9 (P2): Route editor footer Cancel through guard_close when dirty
- [x] Verification: Update/add offline tests, check e2e selectors, run gleam format/test and impeccable detect

## Summary of Changes

- **F1 (P0):** Added `#app a:where(.ctl)`, `#app a:where(.ctl:hover)`, and `#app a:where(.ctl):focus-visible` in `src/nexus/ui/page.gleam` to reset Pico `[role=button]` solid blue fill/color and add the solid 2px primary focus ring without overriding `#app .ctl` sizing.
- **F2 / F10 (P1):** Migrated `api_key_row` Revoke and `user_row` Delete to shared `.confirm-delete` strips with `keep_button`, removed `.confirm-inline`, added `.api-key-row` to `inline_focus_js`, and added `DeletingUser`, `RevokingApiKey`, and `UpdatingUserRole` `PendingOp` variants with busy/disabled states and duplicate-request guards.
- **F3 (P1):** Routed section-level Users (`user_last_error`) and Account (`account_pw_error`, `api_key_error`) errors into `#settings-alert` (using `active_tab` so non-admin Account errors render too), suppressed `#settings-alert` when `user_add_editor` displays inline errors, and cleared them on `ErrorDismissed`.
- **F4 (P1):** Added `.badge.err` (with `#app .settings-page .badge.{off,warn,err}` specificity) for `Errored(_)` plugin/MCP rows, applied `.badge.off` to disabled users and expired API keys, and standardized Add CTAs to `Add bot`, `Add provider`, `Add MCP server`, and `Add user`.
- **F5 (P1):** Replaced raw UTC RFC3339 timestamps in `api_key_row`, `mcp_row`, and `mcp_edit_editor` with `<time class="ts" datetime="..." data-epoch="...">` and extended `timestamps_js` with `futureLabel` (`data-future`) for expiry countdowns.
- **F6 / F10 (P1/P2):** Added `autocomplete="off"` to `#user-add-username` and `autocomplete="new-password"` to `#user-add-password` and `user_row` password reset; visually separated `Sign out` (`.account-logout-form` right-aligned + quiet-danger hover/focus); applied Signal Blue primary submit styling to `#account-pw-submit` and `#api-key-create-submit`.
- **F9 (P2):** Routed all 8 Settings editor footer `Cancel` handlers through `guard_close` when `dialog_dirty` is true.
- **Verification:** Updated affected assertions and added `settings_recritique_p0_p1_f1_to_f6_f9_f10_test` in `test/ui_test.gleam`. `gleam format --check src test`, `gleam test` (1359 passed, 0 failures), and `impeccable detect` (0 anti-patterns) all pass.
