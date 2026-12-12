---
# nexus-9uih
title: 'Auth P2: scoped API keys (schema, bearer auth, and Settings UI)'
status: todo
type: task
priority: normal
created_at: 2026-12-12T21:16:24Z
updated_at: 2026-12-12T21:16:24Z
parent: nexus-ezjn
blocked_by:
    - nexus-v4an
---

Implement Phase 2 scoped API keys from docs/plans/auth.md (§2):

- [ ] Add migration sql/migrations/0010_api_keys.sql (api_key table with account_id FK, name, key_prefix, unique token_hash, role, expires_at, last_used_at)
- [ ] Add SQL queries + squirrel regeneration + store/store_mock callbacks for api_key CRUD and token lookup
- [ ] Mint nxk_<prefix>_<random> tokens (plaintext returned once, SHA-256 stored) and enforce role ceiling (effective role = min(key.role, account.role); reject disabled accounts and expired keys)
- [ ] Resolve Authorization: Bearer nxk_... in src/nexus/web.gleam into Principal(..., ApiKey(id)) flowing through the Phase 1 role matrix
- [ ] Add API Keys management section in Settings → Account (and admin view/revoke in Settings → Users)
- [ ] Evaluate retiring or documenting NEXUS_UI_TOKEN once e2e and NixOS VM tests have migrated
- [ ] Add unit and route tests for scoped API keys (admin, member, readonly, demotion clamping, expiry, revocation)
