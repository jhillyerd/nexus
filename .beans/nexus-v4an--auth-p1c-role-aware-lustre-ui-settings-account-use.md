---
# nexus-v4an
title: 'Auth P1c: role-aware Lustre UI, Settings Account & Users tabs, and e2e updates'
status: completed
type: task
priority: high
created_at: 2026-12-12T21:16:19Z
updated_at: 2026-12-12T22:12:08Z
parent: nexus-ezjn
blocked_by:
    - nexus-4lh4
---

Implement Phase 1 Lustre UI role gating, Settings Account/Users management, and e2e updates from docs/plans/auth.md (§1.5–1.6):

- [x] Pass authenticated auth.Principal into ui.Flags via src/nexus/ui/runtime.gleam
- [x] Enforce roles in src/nexus/ui.gleam (hide/reject composer and mutations for readonly; show Account tab and allow thread + node pairing for member; full Settings tabs + Users for admin)
- [x] Add Settings → Account tab (current user/role, change password revoking other sessions, sign out, sign out other sessions)
- [x] Add Settings → Users tab for admin (list, create, edit role, disable/enable, reset password, delete; enforce last-active-admin guard; revoke sessions on disable/reset)
- [x] Add offline UI tests in test/ui_test.gleam covering role gating and Account/Users Settings flows
- [x] Update e2e/browser.spec.mjs to exercise /setup → cookie session → chat → /logout → /login (no ?token= in browser URLs)

## Summary of Changes

- Passed authenticated `auth.Principal` from `src/nexus/web.gleam` through `src/nexus/ui/runtime.gleam` into `ui.Flags` and `ui.Model`.
- Enforced role-based UI gating in `src/nexus/ui.gleam`: `readonly` hides/rejects composer, new-thread, thread mutations, compaction, and node pairing; `member` gets full chat + node pairing with Account-only Settings; `admin` gets full Settings including Users.
- Added Settings → Account tab (username/role display, self-service password change revoking other sessions, sign out other sessions, sign out via `POST /logout`) and admin-only Settings → Users tab (list, create, role edit, disable/enable, password reset, delete with last-active-admin error feedback) in `src/nexus/ui/settings.gleam`.
- Added offline UI tests for `readonly`, `member`, and `admin` flows in `test/ui_test.gleam`.
- Updated `e2e/browser.spec.mjs` to exercise `/setup` → cookie session → `/logout` → `/login` with no `?token=` in browser URLs (syntax-checked with `node --check`).
