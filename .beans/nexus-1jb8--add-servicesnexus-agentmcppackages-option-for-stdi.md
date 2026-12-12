---
# nexus-1jb8
title: Add services.nexus-agent.mcpPackages option for stdio MCP server launchers (#247)
status: completed
type: feature
priority: normal
created_at: 2026-12-12T19:13:46Z
updated_at: 2026-12-12T19:14:43Z
---

Add `services.nexus-agent.mcpPackages` to `nix/module.nix` so NixOS deployments can prepend packages (such as `pkgs.nodejs` for `npx` or `pkgs.uv` for `uvx`) to the `nexus-agent.service` unit `PATH` without reaching into `systemd.services`.

Tasks:
- [x] Add `services.nexus-agent.mcpPackages` option and wire `systemd.services.nexus-agent.path = cfg.mcpPackages` in `nix/module.nix`, and clarify `workspace.packages` description
- [x] Add evaluation test cases for `mcpPackages` in `nix/module-test.nix`
- [x] Document `mcpPackages` and clarify `workspace.packages` scope in `docs/nixos.md`
- [x] Run `nix build .#checks.x86_64-linux.nixos-module-hardening` to verify

## Summary of Changes

- Added `services.nexus-agent.mcpPackages` (`listOf package`, default `[]`) in `nix/module.nix`, wired to `systemd.services.nexus-agent.path = cfg.mcpPackages` so packages are prepended to the service `PATH` ahead of NixOS defaults.
- Clarified `workspace.packages` description in `nix/module.nix` and `docs/nixos.md` to note it applies only to workspace `bash` commands, not stdio MCP servers.
- Added `mcpPackages` evaluation coverage in `nix/module-test.nix` verifying `environment.PATH` prefix ordering and that `NEXUS_WORKSPACE_TOOLCHAIN` is unchanged.
- Documented `mcpPackages` with an example in `docs/nixos.md`.
- Verified with `nix build --no-link .#checks.x86_64-linux.nixos-module-hardening`.
