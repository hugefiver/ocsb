{
  description = "ocsb - Nix sandbox for OpenCode with isolated filesystem and workspace branching";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    hermes-agent = {
      url = "github:NousResearch/hermes-agent/v0.23.6";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Track ironclaw releases. The "latest" alias (`ironclaw-src`) points at the
    # newest tag we ship; retained older releases are pinned independently and
    # remain buildable as `ironclaw_v0_28_1`, etc. Retention policy:
    #   - keep two 0.<minor> series;
    #   - keep two releases for the newest 0.<minor> series;
    #   - keep only the latest release for older retained series, unless that
    #     series gets post-newer-series updates, then append and retain those two
    #     follow-up releases.
    ironclaw-src = {
      url = "github:nearai/ironclaw/ironclaw-v0.29.0";
      flake = false;
    };
    ironclaw-src-v0_28_2 = {
      url = "github:nearai/ironclaw/faf2ed446534a4bb403b375da05061ed636427fb";
      flake = false;
    };
  };

  outputs = inputs@{ self, nixpkgs, hermes-agent, ironclaw-src, ironclaw-src-v0_28_2, ... }:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
      lib = nixpkgs.lib;

      mkPkgs = system: nixpkgs.legacyPackages.${system};

      # Latest first. The first entry's package becomes the unversioned
      # `ironclaw` / `ironclaw-sandbox` aliases.
      ironclawVersionSeries = [
        {
          series = "0.29";
          releases = [
            { slug = "v0_29_0"; version = "0.29.0"; src = ironclaw-src; }
          ];
        }
        {
          series = "0.28";
          releases = [
            { slug = "v0_28_2"; version = "0.28.2"; src = ironclaw-src-v0_28_2; }
          ];
        }
      ];

      ironclawVersions = lib.concatMap (series: series.releases) ironclawVersionSeries;

      # Micro-architecture variants. The first entry is the unsuffixed default
      # (psABI x86-64-v1, baseline). Additional entries produce parallel
      # packages with `_<archSlug>` appended to every name.
      ironclawArchs = [
        { archSlug = ""; microArch = "x86-64"; }
        { archSlug = "x86_64_v3"; microArch = "x86-64-v3"; }
      ];

      ironclawArchsFor = system:
        if system == "x86_64-linux" then ironclawArchs else [ (builtins.head ironclawArchs) ];
    in
    {
      lib.mkSandbox = { system ? "x86_64-linux" }:
        let
          pkgs = mkPkgs system;
        in
        import ./lib/mkSandbox.nix { inherit pkgs; lib = nixpkgs.lib; };

      nixModules.dssb = import ./dssb/module.nix;

      packages = forAllSystems (system:
        let
          pkgs = mkPkgs system;
          mkSandbox = import ./lib/mkSandbox.nix { inherit pkgs; lib = nixpkgs.lib; };
          dssbProject = import ./dssb {
            inherit pkgs mkSandbox;
            dssbModule = self.nixModules.dssb;
          };

          # Prefer nixpkgs runtime tools over upstream pm/lock.json prebuilt
          # tarballs so hermes-agent shares the root nixpkgs closure and binary
          # cache. Build-only pnpm stays pinned to upstream's exact version
          # (required by package.json preinstall and pnpm-deps-hash), with
          # upstream's patchelf-0.19.2-only patch bypassed on other patchelf
          # versions.
          hermesAgentPackage = hermes-agent.packages.${system}.default.override (prev: {
            pmPackages = prev.pmPackages // {
              node = pkgs.nodejs_26;
              ffmpeg = pkgs.ffmpeg-headless;
              ripgrep = pkgs.ripgrep;
              python = pkgs.python314;
              uv = pkgs.uv;
              pnpm = prev.pmPackages.pnpm.overrideAttrs (old: {
                nativeBuildInputs =
                  if pkgs.patchelf.version != "0.19.2" then
                    map (dep: if (dep.pname or null) == "patchelf" then pkgs.patchelf else dep) (old.nativeBuildInputs or [ ])
                  else
                    (old.nativeBuildInputs or [ ]);
              });
            };
          });
          hermesServicePackage = import ./lib/hermes-service.nix { inherit pkgs; };
          mkHermesAgentSandboxBase = mkSandbox (import ./templates/hermes-agent.nix {
            inherit pkgs hermesAgentPackage hermesServicePackage;
          });

          mkHermesAgentSandboxBin = pkgs.callPackage ./scripts/hermes-wrapper.nix {
            inherit mkHermesAgentSandboxBase;
          };

          mkHermesAgentNixConfigSandboxBase = mkSandbox (import ./templates/hermes-agent-nix-config.nix {
            inherit pkgs hermesAgentPackage hermesServicePackage;
          });
          mkHermesAgentNixConfigSandboxBin = pkgs.callPackage ./scripts/hermes-wrapper.nix {
            mkHermesAgentSandboxBase = mkHermesAgentNixConfigSandboxBase;
          };

          mkIronclawPackage = { src, version, microArch, ... }: pkgs.callPackage ./pkgs/ironclaw.nix {
            ironclaw-src = src;
            inherit version microArch;
          };

          sidecarGate = pkgs.callPackage ./pkgs/sidecar-gate.nix { };

          mkIronclawSandboxBase = ironclawPackage: mkSandbox (import ./templates/ironclaw.nix {
            inherit pkgs ironclawPackage;
          });

          # `slug` controls wrapper/package names. `persistSlug` controls the
          # default state directory and intentionally omits arch suffixes so
          # optimized wrappers reuse the same Ironclaw data for a version.
          mkSandboxBin = { slug, persistSlug ? slug, ironclawSandboxBase }: pkgs.callPackage ./scripts/ironclaw-wrapper.nix {
            inherit slug persistSlug ironclawSandboxBase sidecarGate;
            sidecarTestHookMode = "none";
          };

          # Build per-version × per-arch package + sandbox wrapper.
          # First entry of ironclawVersions × first entry of ironclawArchs is
          # the "latest baseline" → `ironclaw` / `ironclaw-sandbox` aliases.
          # Per-arch suffix appended after version slug; empty archSlug means
          # the unsuffixed (baseline x86-64-v1) variant.
          versionEntries = lib.concatMap (v:
            lib.concatMap (a:
              let
                pkg = mkIronclawPackage (v // { inherit (a) microArch; });
                base = mkIronclawSandboxBase pkg;
                archSuffix = if a.archSlug == "" then "" else "_${a.archSlug}";
                fullSlug = "${v.slug}${archSuffix}";
              in
              [
                { name = "ironclaw_${fullSlug}"; value = pkg; }
                { name = "ironclaw-sandbox_${fullSlug}"; value = mkSandboxBin { slug = "_${fullSlug}"; persistSlug = "_${v.slug}"; ironclawSandboxBase = base; }; }
              ]
            ) (ironclawArchsFor system)
          ) ironclawVersions;

          versionAttrs = lib.listToAttrs versionEntries;

          latestVersion = builtins.head ironclawVersions;
          baselineArch = builtins.head (ironclawArchsFor system);
          latestPkg = mkIronclawPackage (latestVersion // { inherit (baselineArch) microArch; });
          latestBase = mkIronclawSandboxBase latestPkg;

          # Per-arch latest aliases (e.g. `ironclaw_x86_64_v3` = latest version
          # at arch v3). The baseline arch is the unsuffixed `ironclaw`.
          latestArchEntries = lib.concatMap (a:
            if a.archSlug == "" then [] else
            let
              pkg = mkIronclawPackage (latestVersion // { inherit (a) microArch; });
              base = mkIronclawSandboxBase pkg;
            in
            [
              { name = "ironclaw_${a.archSlug}"; value = pkg; }
              { name = "ironclaw-sandbox_${a.archSlug}"; value = mkSandboxBin { slug = "_${a.archSlug}"; persistSlug = ""; ironclawSandboxBase = base; }; }
            ]
          ) (ironclawArchsFor system);
          latestArchAttrs = lib.listToAttrs latestArchEntries;
        in
        {
          default = mkSandbox (import ./templates/opencode.nix { inherit pkgs; });

          dsh = dssbProject.package;
          dssb = dssbProject.wrapper;

          ocsb-sidecar-gate = sidecarGate;

          hermes-agent = hermesAgentPackage;
          hermes-agent-sandbox = mkHermesAgentSandboxBin;
          hermes-agent-sandbox-nix-config = mkHermesAgentNixConfigSandboxBin;

          # Aliases pointing at the latest tracked release (baseline arch).
          ironclaw = latestPkg;
          ironclaw-sandbox = mkSandboxBin { slug = ""; ironclawSandboxBase = latestBase; };
        } // versionAttrs // latestArchAttrs
      );

      # CI checks — build sandbox variants to verify they evaluate and build.
      # Versioned ironclaw builds are NOT in checks (heavy Rust compile);
      # they remain buildable on demand via `nix build .#ironclaw_v0_XX_X`.
      checks = forAllSystems (system:
        let
          pkgs = mkPkgs system;
          mkSandbox = import ./lib/mkSandbox.nix { inherit pkgs; lib = nixpkgs.lib; };
          fakeDsh = pkgs.writeShellScriptBin "dsh" ''
            printf '%s\n' 'fake dsh check'
          '';
          fakeDssbProject = import ./dssb {
            inherit pkgs mkSandbox;
            dssbModule = self.nixModules.dssb;
            dshPackage = fakeDsh;
          };
        in
        {
          default = self.packages.${system}.default;

          dssb-module-test = fakeDssbProject.sandboxBase;

          ironclaw-retention-policy =
            let
              actualRetention = map (series: {
                inherit (series) series;
                releases = map (release: {
                  inherit (release) slug version;
                }) series.releases;
              }) ironclawVersionSeries;
              expectedRetention = [
                {
                  series = "0.29";
                  releases = [
                    { slug = "v0_29_0"; version = "0.29.0"; }
                  ];
                }
                {
                  series = "0.28";
                  releases = [
                    { slug = "v0_28_2"; version = "0.28.2"; }
                  ];
                }
              ];
            in
            assert actualRetention == expectedRetention;
            pkgs.runCommand "ironclaw-retention-policy" { } ''
              printf '%s\n' '${builtins.toJSON actualRetention}' > $out
            '';

          net-test = mkSandbox ({ pkgs, ... }: {
            app.name = "ocsb-net-test";
            packages = with pkgs; [ coreutils curl jq iptables iproute2 ];
            workspace = { strategy = "direct"; baseDir = ".ocsb"; name = "_"; };
            network.enable = true;
            env = {};
            mounts.ro = [];
            mounts.rw = [];
          });

          dual-layer-test = mkSandbox ({ pkgs, ... }: {
            app.name = "ocsb-dual-test";
            packages = with pkgs; [ coreutils curl jq iproute2 gnugrep ];
            workspace = {
              strategy = "direct";
              baseDir = ".ocsb";
              name = "_";
              sandboxDir = "/workspace";
            };
            experimental.dualLayer = true;
            env = {};
            mounts.ro = [];
            mounts.rw = [];
          });

          dual-layer-home-test = mkSandbox ({ pkgs, ... }: {
            app.name = "ocsb-dual-home-test";
            packages = with pkgs; [ coreutils curl jq iproute2 gnugrep ];
            workspace = {
              strategy = "direct";
              baseDir = ".ocsb";
              name = "_";
              sandboxDir = "/home/sandbox";
            };
            experimental.dualLayer = true;
            env = {};
            mounts.ro = [];
            mounts.rw = [];
          });

          host-daemon-test = mkSandbox ({ pkgs, ... }: {
            app.name = "ocsb-host-daemon-test";
            packages = with pkgs; [ coreutils nix ];
            workspace = { strategy = "direct"; baseDir = ".ocsb"; name = "_"; };
            experimental.nixStoreMode = "host-daemon";
            env = {};
            mounts.ro = [];
            mounts.rw = [];
          });
        }
      );

      devShells = forAllSystems (system:
        let
          pkgs = mkPkgs system;
          defaultTestTools = [
            self.packages.${system}.default
          ];
        in
        {
          default = pkgs.mkShell {
            packages = defaultTestTools;
          };

          # CI-only native backend environment. Podman comes from the locked
          # root nixpkgs input and is not a product runtime dependency.
          backend-test = pkgs.mkShell {
            packages = defaultTestTools ++ [ pkgs.podman ];
          };
        }
      );
    };
}
