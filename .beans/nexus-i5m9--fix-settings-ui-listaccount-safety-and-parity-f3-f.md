---
# nexus-i5m9
title: Fix Settings UI list/account safety and parity (F3, F4, F6, F10, F11)
status: completed
type: task
priority: high
created_at: 2026-12-18T18:18:06Z
updated_at: 2026-12-18T19:51:02Z
---

Phase 1, Track 2 of the Settings UI critique remediation — fixing broken and unsafe list/account controls:

- [x] F3 (P1): Fix MCP row delete & confirm strip classes and keep_button safe autofocus
- [x] F4 (P1): Add Copy button to one-time API key banner using delegated clipboard pattern
- [x] F6 (P1): Guard high-stakes one-click actions (MCP Disconnect, User Disable, Account Sign out other sessions) with inline two-step confirmation + guard is_self in user_row
- [x] F10 (P2): Account & Users loading_line / load_failed_row parity, shared .retry-load-btn coarse-pointer touch targets, and busy states on Update password / Create user / Save password
- [x] F11 (P2): Users inline Reset Password accessible label + Cancel button, and Add User Cancel button + dirty-discard guard
- [x] Offline tests in test/ui_test.gleam + gleam format + gleam test + impeccable detect

## Summary of Changes

- **F3 (MCP delete & confirm strip):** Replaced undefined `.danger-btn` / `.confirm-strip` / `.confirm-actions` classes in `mcp_row` (`src/nexus/ui/settings.gleam`) with `settings_danger_control(...)` (`.ctl.danger-quiet`), `.confirm-delete` (`role="status"`, `aria-live="polite"`, `attr.hidden(!is_confirm)`), `.danger` confirm button, and `keep_button(s.name, deleting, McpDeleteCancelled)` (`data-confirm-cancel`).
- **F4 (API key banner Copy button):** Added `#api-key-minted-copy` (`data-api-key-copy="true"`) next to `#api-key-minted-value` in `account_api_keys_box`, backed by a delegated `[data-api-key-copy]` clipboard handler in `pairing_js()` (`src/nexus/ui/page.gleam`).
- **F6 (Two-step guards & `is_self` lock-out protection):** Added inline `.confirm-delete` + `keep_button` two-step confirmations for MCP OAuth `Disconnect`, User `Disable`, and Account `Sign out other sessions` (including non-admin allowlist + `inline_focus_js` support for `.user-row` and `.account-sessions-actions`). Disabled self-demote (`Role` `<select>`), self-disable, and self-delete controls for `is_self` in `user_row` with explanatory titles and update-side guards.
- **F10 (Account & Users parity):** Replaced plain loading text and `.empty-state` blocks in Account API keys and Users with `loading_line()`, `load_failed_row()`, and `stale_refresh_row()`; added shared `.retry-load-btn` class to all Settings Retry buttons and targeted `#app .retry-load-btn` in `@media (pointer: coarse)` 44px touch-target rules; added `disabled` / `aria-busy="true"` / `"Saving…"` busy states to `Update password`, `Create user`, and `Save password`.
- **F11 (Users Reset Password & Add User escape/a11y):** Added `aria-label="New password for <username>"` and a `Cancel` button (`UserResetPwCancelled`) to `user-reset-pw-form`, and added `#user-add-cancel` (`UserAddCancelled`) plus `DialogTouched` / `guard_close` dirty-discard confirmation on close and tab-switch to `user-add-form`.
- **Verification:** Added offline regression test `settings_phase1_track2_list_account_safety_and_parity_test` in `test/ui_test.gleam`; `gleam format --check src test`, `gleam test` (1355 passed, 0 failures), and `impeccable detect` (0 anti-patterns) all pass.

- **OCR review follow-up (watchdog parity):** Unified the 5 Account/Users busy states (`ChangingAccountPassword`, `SigningOutOtherSessions`, `AddingUser`, `ResettingUserPassword`, `DisablingUser`) onto `PendingOp` + `arm_pending` + `Settled(gen, reply)` + `PendingOpTimedOut(gen)` (and cleared `mcp_oauth_confirm_disconnect` on MCP OAuth timeout), with recursive `Settled` authorization in `is_non_admin_allowed_msg` and offline watchdog/auth tests.
