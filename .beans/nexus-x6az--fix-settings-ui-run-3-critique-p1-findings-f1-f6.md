---
# nexus-x6az
title: Fix Settings UI Run 3 critique P1 findings (F1-F6)
status: completed
type: task
priority: high
created_at: 2026-12-19T19:19:29Z
updated_at: 2026-12-19T19:33:57Z
---

Implement the 6 P1 findings (F1-F6) from the Settings UI Run 3 critique:

- [x] F1: Add role="region" to settings_editor_shell root_attrs
- [x] F2: Add inline errors & aria-invalid on Account password and API key forms (suppress duplicate #settings-alert)
- [x] F3: Add visible label, inline error, aria-invalid, and focus/Escape handling on Users inline Reset password
- [x] F4: Add entity-qualified aria-label on Users Disable/Enable and Reset password buttons
- [x] F5: Require explicit confirmation before committing User Role select privilege changes
- [x] F6: Hide mobile .settings-nav below 900px while a full-screen editor is active
- [x] Update/add offline tests in test/ui_test.gleam (and check e2e/browser.spec.mjs)
- [x] Run gleam format, gleam test, and impeccable detect

## Summary of Changes

Implemented all 6 P1 findings (`F1`–`F6`) from the Settings UI Run 3 critique:

- **F1 (`src/nexus/ui/settings.gleam`):** Added `role="region"` to `settings_editor_shell` `root_attrs` so every full-screen Settings editor exposes a valid named ARIA landmark with `aria-labelledby`.
- **F2 (`src/nexus/ui/settings.gleam`):** Added `AccountPwField` / `ApiKeyField` error classification, inline `field_error` + `invalid_field_attrs` (`aria-invalid` + `aria-describedby`), and `form_error` slots to `#account-password-form` and `#api-key-create-form`, while suppressing duplicate `#settings-alert` when displayed inline (API key revocation errors continue routing to `#settings-alert`).
- **F3 (`src/nexus/ui/settings.gleam`, `src/nexus/ui/page.gleam`):** Added a visible `<label class="user-reset-pw-field">`, inline `field_error` + `invalid_field_attrs` (suppressing duplicate `#settings-alert`), and `data-reset-pw-trigger` to Users inline `Reset password`. Extended `inline_focus_js` to autofocus the password input on mount, intercept `Escape` to click `Cancel`, and restore focus to the row trigger on cancel/unmount; guarded `shortcuts_js` so `Escape` inside `form.user-reset-pw-form` never exits Settings.
- **F4 (`src/nexus/ui/settings.gleam`):** Added username-qualified `aria-label` attributes (`"Disable user <name>"` / `"Enable user <name>"`, `"Reset password for <name>"`) on Users row action buttons.
- **F5 (`src/nexus/ui/settings.gleam`, `src/nexus/ui/page.gleam`):** Changed Users role `<select>` from immediate mutation to two-step confirmation (`user_confirm_role`, `UserRoleConfirmed`, `UserRoleCancelled`, keyed `<select>` via `user_role_select_gen`) using an inline `.confirm-delete` strip with safe `keep_button` autofocus and `data-confirm-return="role"` focus restoration back to the `<select>`.
- **F6 (`src/nexus/ui/page.gleam`):** Hid `.settings-nav` below `900px` whenever a full-screen editor is active (`.settings-page:has([data-settings-editor="true"]) > .settings-nav { display: none; }`).
- **Tests (`test/ui_test.gleam`):** Updated 3 assertions for the new inline error, label, and role-confirmation flows and added `settings_critique_r3_p1_f1_to_f6_test`. Verified `gleam format --check src test`, `gleam test` (1361 passed, 0 failures), and `impeccable detect` (0 anti-patterns).
