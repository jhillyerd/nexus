---
# nexus-cum2
title: 'Auth P1a: account & session persistence and auth crypto module'
status: todo
type: task
priority: high
created_at: 2026-12-12T21:16:09Z
updated_at: 2026-12-12T21:16:09Z
parent: nexus-ezjn
---

Implement Phase 1 persistence and core auth primitives from docs/plans/auth.md (§1.1–1.2, §1.6):

- [ ] Add migration sql/migrations/0009_auth_accounts.sql (account + account_session tables, case-insensitive unique username index, timestamptz columns)
- [ ] Add SQL queries under src/nexus/store/sql/ (atomic insert_initial_admin, account CRUD, last-active-admin guard, session insert/lookup/touch/delete/prune) and regenerate with squirrel
- [ ] Extend src/nexus/store.gleam and test/store_mock.gleam with Account and AccountSession callbacks
- [ ] Add src/nexus/auth.gleam and PBKDF2-SHA256 FFI helper in nexus_crypto_ffi.erl (password hashing/verification, 32-byte session tokens + SHA-256 hashing, Role/AuthMethod/Principal types, username/password validation, permission helpers)
- [ ] Add offline unit tests in test/auth_test.gleam
