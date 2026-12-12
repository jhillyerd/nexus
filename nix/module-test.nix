{
  nixpkgs,
  pkgs,
  self,
}:

let
  inherit (nixpkgs) lib;

  evalNexus =
    extra:
    let
      eval = lib.nixosSystem {
        inherit (pkgs.stdenv.hostPlatform) system;
        modules = [
          self.nixosModules.default
          {
            system.stateVersion = "25.05";
            fileSystems."/" = {
              device = "nodev";
              fsType = "tmpfs";
            };
            boot.loader.grub.enable = false;
            services.nexus-agent = {
              enable = true;
            }
            // extra;
          }
        ];
      };
    in
    {
      assertions = eval.config.assertions;
      service = eval.config.systemd.services.nexus-agent;
    };

  cases = {
    bwrap = {
      eval = evalNexus {
        workspace = {
          enable = true;
          sandbox = "bwrap";
        };
      };
      sandboxBinSuffix = "/bin/bwrap";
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
      eval = evalNexus {
        workspace = {
          enable = true;
          sandbox = "nono";
          stateDir = "/var/lib/nexus/sandbox-state";
        };
      };
      sandboxBinSuffix = "/bin/nono";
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
      eval = evalNexus {
        workspace = {
          enable = true;
          sandbox = "none";
        };
      };
      sandboxBinSuffix = null;
      expected = {
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        ProtectControlGroups = true;
      };
    };

    disabled = {
      eval = evalNexus {
        workspace.enable = false;
      };
      sandboxBinSuffix = null;
      expected = {
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        ProtectControlGroups = true;
      };
    };

    mcpPackages = {
      eval = evalNexus {
        mcpPackages = [ pkgs.hello ];
      };
      sandboxBinSuffix = "/bin/bwrap";
      expected = { };
      expectedPathPrefix = "${pkgs.hello}/bin:";
      expectedToolchain = cases.bwrap.eval.service.environment.NEXUS_WORKSPACE_TOOLCHAIN;
    };
  };

  failures = lib.concatLists (
    lib.mapAttrsToList (
      name: spec:
      let
        sc = spec.eval.service.serviceConfig;
        env = spec.eval.service.environment;
        failedAssertions = map (a: "${name}: assertion failed: ${a.message}") (
          builtins.filter (a: !a.assertion) spec.eval.assertions
        );
        sandboxBinFailures =
          if spec.sandboxBinSuffix != null then
            let
              bin = env.NEXUS_WORKSPACE_SANDBOX_BIN or "";
            in
            lib.optional (!lib.hasSuffix spec.sandboxBinSuffix bin)
              "${name}: NEXUS_WORKSPACE_SANDBOX_BIN expected suffix ${spec.sandboxBinSuffix}, got ${builtins.toJSON bin}"
          else
            lib.optional (env ? NEXUS_WORKSPACE_SANDBOX_BIN)
              "${name}: unexpected NEXUS_WORKSPACE_SANDBOX_BIN=${builtins.toJSON env.NEXUS_WORKSPACE_SANDBOX_BIN}";
        pathFailures =
          let
            path = builtins.unsafeDiscardStringContext (env.PATH or "");
            helloBin = builtins.unsafeDiscardStringContext "${pkgs.hello}/bin";
          in
          lib.optionals (spec ? expectedPathPrefix) (
            let
              prefix = builtins.unsafeDiscardStringContext spec.expectedPathPrefix;
            in
            lib.optional (!lib.hasPrefix prefix path)
              "${name}: environment.PATH expected prefix ${prefix}, got ${builtins.toJSON path}"
          )
          ++ lib.optionals (!(spec ? expectedPathPrefix)) (
            lib.optional (lib.hasInfix helloBin path)
              "${name}: unexpected ${helloBin} in environment.PATH=${builtins.toJSON path}"
          );
        toolchainFailures = lib.optionals (spec ? expectedToolchain) (
          let
            got = env.NEXUS_WORKSPACE_TOOLCHAIN or "";
          in
          lib.optional (got != spec.expectedToolchain)
            "${name}: NEXUS_WORKSPACE_TOOLCHAIN expected ${builtins.toJSON spec.expectedToolchain}, got ${builtins.toJSON got}"
        );
        serviceConfigFailures = lib.concatLists (
          lib.mapAttrsToList (
            attr: want:
            let
              got = sc.${attr};
            in
            lib.optional (got != want)
              "${name}: serviceConfig.${attr} expected ${builtins.toJSON want}, got ${builtins.toJSON got}"
          ) spec.expected
        );
      in
      failedAssertions ++ sandboxBinFailures ++ pathFailures ++ toolchainFailures ++ serviceConfigFailures
    ) cases
  );
in
assert lib.assertMsg (failures == [ ]) (
  "nexus-agent module hardening check failed:\n" + lib.concatStringsSep "\n" failures
);
pkgs.runCommand "nexus-module-hardening" { } ''
  touch "$out"
''
