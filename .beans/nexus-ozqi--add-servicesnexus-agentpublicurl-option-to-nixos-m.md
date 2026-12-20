---
# nexus-ozqi
title: Add services.nexus-agent.publicUrl option to NixOS module
status: completed
type: feature
priority: normal
created_at: 2026-12-20T17:56:40Z
updated_at: 2026-12-20T19:01:46Z
---

Expose NEXUS_PUBLIC_URL as a first-class services.nexus-agent.publicUrl option in nix/module.nix, cover it in nix/module-test.nix, and document it in docs/nixos.md.

- [x] Add publicUrl option and NEXUS_PUBLIC_URL env wiring in nix/module.nix
- [x] Add evaluation test cases in nix/module-test.nix (default unset + configured value)
- [x] Document publicUrl in docs/nixos.md
- [x] Verify with nix evaluation check

## Summary of Changes

- Added `services.nexus-agent.publicUrl` (`nullOr (strMatching "^https?://[^[:space:]/?#]+/?$")`, default `null`) to `nix/module.nix`, wiring it to `NEXUS_PUBLIC_URL` when set.
- Added evaluation test coverage in `nix/module-test.nix` verifying `NEXUS_PUBLIC_URL` is omitted by default, populated when `publicUrl` is configured, and rejected at eval time for invalid origin URLs.
- Documented `publicUrl` in `docs/nixos.md` (options list and reverse-proxy example).
- Verified with `nix build .#checks.x86_64-linux.nixos-module-hardening --no-link`.
