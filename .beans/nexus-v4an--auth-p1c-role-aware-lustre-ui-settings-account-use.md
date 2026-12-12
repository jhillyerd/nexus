---
# nexus-v4an
title: 'Auth P1c: role-aware Lustre UI, Settings Account & Users tabs, and e2e updates'
status: todo
type: task
priority: high
created_at: 2026-12-12T21:16:19Z
updated_at: 2026-12-12T21:16:19Z
parent: nexus-ezjn
blocked_by:
    - nexus-4lh4
---

Implement Phase 1 Lustre UI role gating, Settings Account/Users management, and e2e updates from docs/plans/auth.md (§1.5–1.6):

- [ ] Pass authenticated auth.Principal into ui.Flags via src/nexus/ui/runtime.gleam
- [ ] Enforce roles in src/nexus/ui.gleam (hide/reject composer and mutations for readonly; show Account tab and allow thread + node pairing for member; full Settings tabs + Users for admin)
- [ ] Add Settings → Account tab (current user/role, change password revoking other sessions, sign out, sign out other sessions)
- [ ] Add Settings → Users tab for admin (list, create, edit role, disable/enable, reset password, delete; enforce last-active-admin guard; revoke sessions on disable/reset)
- [ ] Add offline UI tests in test/ui_test.gleam covering role gating and Account/Users Settings flows
- [ ] Update e2e/browser.spec.mjs to exercise /setup → cookie session → chat → /logout → /login (no ?token= in browser URLs)
