{
  nixpkgs,
  pkgs,
  self,
}:

let
  inherit (nixpkgs) lib;

  evalServiceConfig =
    extra:
    (lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        self.nixosModules.default
        {
          system.stateVersion = "25.05";
          services.nexus-agent = {
            enable = true;
          }
          // extra;
        }
      ];
    }).config.systemd.services.nexus-agent.serviceConfig;

  cases = {
    bwrap = {
      cfg = evalServiceConfig {
        workspace = {
          enable = true;
          sandbox = "bwrap";
        };
      };
      expected = {
        ProtectKernelTunables = false;
        ProtectKernelLogs = false;
        ProtectHostname = false;
        RestrictNamespaces = false;
        ProtectControlGroups = false;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelModules = true;
        ProtectClock = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
      };
    };

    nono = {
      cfg = evalServiceConfig {
        workspace = {
          enable = true;
          sandbox = "nono";
          stateDir = "/var/lib/nexus/sandbox-state";
          sandboxPackage = pkgs.coreutils;
        };
      };
      expected = {
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        ProtectControlGroups = false;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelModules = true;
        ProtectClock = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
      };
    };

    none = {
      cfg = evalServiceConfig {
        workspace = {
          enable = true;
          sandbox = "none";
        };
      };
      expected = {
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        ProtectControlGroups = true;
      };
    };

    disabled = {
      cfg = evalServiceConfig {
        workspace.enable = false;
      };
      expected = {
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        ProtectControlGroups = true;
      };
    };
  };

  failures = lib.concatLists (
    lib.mapAttrsToList (
      name: spec:
      lib.concatLists (
        lib.mapAttrsToList (
          attr: want:
          let
            got = spec.cfg.${attr};
          in
          lib.optional (got != want)
            "${name}: serviceConfig.${attr} expected ${builtins.toJSON want}, got ${builtins.toJSON got}"
        ) spec.expected
      )
    ) cases
  );
in
assert lib.assertMsg (failures == [ ]) (
  "nexus-agent module hardening check failed:\n" + lib.concatStringsSep "\n" failures
);
pkgs.runCommand "nexus-module-hardening" { } ''
  touch "$out"
''
