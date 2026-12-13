---
# nexus-ezjn
title: 'Authentication: user accounts, roles, and scoped API keys (#184)'
status: completed
type: epic
priority: high
created_at: 2026-12-12T21:16:05Z
updated_at: 2026-12-13T00:42:07Z
---

Replace browser bearer-token auth (?token=) with Postgres-backed user accounts, first-run /setup, HttpOnly cookie sessions, shared-workspace role-based access control (admin, member, readonly), Settings Account/Users UI, and scoped API keys. See docs/plans/auth.md and GitHub issue #184.

## Summary of Changes

All phases of the authentication plan (`docs/plans/auth.md`, #184) are complete:
- Phase 1 (P1a, P1b, P1c): Postgres-backed accounts & cookie sessions, first-run `/setup`, `/login`, `/logout`, RBAC (`admin`, `member`, `readonly`), Origin/CSRF hardening, and Settings Account & Users tabs.
- Phase 2 (P2): Scoped `nxk_...` API keys with role ceiling/clamping, expiry, Settings Account & Users management, and updated auth documentation.
