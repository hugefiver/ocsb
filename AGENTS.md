# PROJECT KNOWLEDGE BASE

**Branch:** master
**Scope:** ocsb sandbox framework, Nix flake packaging, Hermes/Ironclaw wrappers, regression tests

## OVERVIEW

ocsb is a Nix sandbox framework with bubblewrap as the default runtime backend and optional Podman/systemd-nspawn runners. The core is a generated launcher in `lib/mkSandbox.nix`; templates and modules feed it declarative options, while shell tests exercise wrapper behavior on Linux.

## STRUCTURE

```text
./
├── flake.nix              # package/check outputs, Hermes + Ironclaw wrappers
├── lib/mkSandbox.nix      # generated ocsb launcher and runtime state logic
├── modules/               # Nix module options for app/env/mounts/network/workspace/backend/experimental
├── templates/             # app presets: OpenCode, Hermes Agent, Ironclaw
├── pkgs/ironclaw.nix      # Ironclaw Rust package derivation and fixed-output deps
├── tests/test_*.sh        # wrapper, strategy, network, Hermes, and Ironclaw regression tests
└── README.md              # user-facing usage and operations docs
```

Root AGENTS.md is sufficient for now: the repo is small and the complex behavior crosses `flake.nix`, `lib/`, `templates/`, `modules/`, and `tests/`.

## WHERE TO LOOK

| Task | Location | Notes |
|---|---|---|
| Change runtime launcher behavior | `lib/mkSandbox.nix` | Generated shell script; verify with wrapper tests. |
| Add/change options | `modules/*.nix` | Keep README and tests in sync. |
| Change runtime backend support | `modules/backend.nix`, `lib/mkSandbox.nix`, `tests/test_backend.sh` | Preserve bubblewrap default and explicit non-bwrap support boundaries. |
| Change Hermes Agent sandbox | `flake.nix`, `templates/hermes-agent.nix`, `tests/test_hermes_agent.sh` | Wrapper owns persist dir, secret env file delivery, and state redirection. |
| Change Ironclaw sandbox | `flake.nix`, `templates/ironclaw.nix`, `tests/test_ironclaw.sh` | Wrapper owns persist dir and state redirection. |
| Change `/nix/store` mode | `lib/mkSandbox.nix`, `modules/experimental.nix` | Do not reintroduce overlayfs on `/nix/store`. |
| Change workspace strategies | `lib/mkSandbox.nix`, `tests/test_wrapper.sh`, strategy-specific tests | Keep state layout and cleanup covered. |
| Update user docs | `README.md` | Chinese user-facing docs are current style. |

## DEV STATE LAYOUT CONTRACT

- Default state base: `$HOME/.cache/ocsb/<project-hash>`.
- Override: `OCSB_STATE_BASE_DIR=/absolute/path`; relative paths must fail.
- Final per-workspace state: `$STATE_BASE_DIR/$WORKSPACE_NAME`, exported inside sandbox as `OCSB_STATE_DIR`.
- Chroot store mode uses `$OCSB_STATE_DIR/chroot/merged/nix/{store,var/nix}` and bind-mounts those paths as `/nix/store` and `/nix/var/nix`.
- Workspace overlayfs state lives under `$OCSB_STATE_DIR/overlay/workspace/{upper,work}`.
- `--overlay-mount` state lives under `$OCSB_STATE_DIR/overlay/mounts/ovl-<hash>/{upper,work}`.
- `--snap-mount` state lives under `$OCSB_STATE_DIR/snapshots/snap-<hash>` and requires the source to be a btrfs subvolume root.
- Legacy cleanup must continue removing old root-level `upper/work`, `ovl-*`, `snap-*`, and old `chroot/nix` layouts.

## BACKEND CONTRACT

- Default backend is `bubblewrap`; it remains the only full-parity backend.
- `backend.type` accepts `bubblewrap`, `podman`, `systemd-nspawn`; runtime override is `--backend ...`.
- Backend identity is recorded as `$OCSB_STATE_DIR/.backend`; do not add backend names into the state path layout.
- Podman/systemd-nspawn v1 reuse host-side prep: lock, `.strategy`, `OCSB_STATE_DIR`, chroot `/nix`, btrfs/git-worktree, `--ro`, `--rw`, and `--snap-mount`.
- Podman/systemd-nspawn v1 intentionally reject `workspace.strategy=overlayfs`, `--overlay-mount`, and `experimental.dualLayer`; do not fake parity.
- Podman maps host/blocked/filtered networking to native `host`/`none`/`slirp4netns:allow_host_loopback=false`; this is not the same as bwrap iptables private-range filtering.
- systemd-nspawn v1 runs the payload with `--user=$(id -u)` but may still require privileged host authorization to start nspawn itself.
- systemd-nspawn v1 supports host/no-network only; filtered networking must fail clearly.

## IRONCLAW CONTRACT

- Latest persist dir defaults to `~/.cache/ocsb/ironclaw/`; versioned wrappers use `~/.cache/ocsb/ironclaw_<version>/`; arch-optimized wrappers do NOT add arch suffixes to the persist dir.
- The wrapper exports `OCSB_STATE_BASE_DIR="$PERSIST_DIR/state"`, so ocsb state is stable at `$PERSIST_DIR/state/ironclaw/` regardless of launch cwd.
- App persistence is wrapper-mounted: `home/` as `/home/sandbox` and Ironclaw workspace/cwd, `data/`, and DB-mode-specific state (`pgdata`/`pgrun` for embedded, `pgdata-sidecar` plus `state/ironclaw-db.env` for sidecar/external DB env delivery). Do not create a separate Ironclaw `workspace/` persist dir.
- Sidecar DB container defaults to the fixed name `ocsb-ironclaw-db` across Ironclaw wrapper variants; `pgdata-sidecar` must be mounted at container `/var/lib/postgresql` for PostgreSQL 18+ images.
- Ironclaw workspace strategy is `direct` with sandboxDir `/home/sandbox`; cwd is not the caller's launch directory.
- Sandbox PATH includes Nix profile bins (`/home/sandbox/.nix-profile/bin` and `/nix/var/nix/profiles/default/bin`) so `nix profile install` outputs are immediately usable.
- Ironclaw network is host (`network.enable = null`) because PostgreSQL must not run as uid 0, while filtered slirp currently needs uid 0 inside the user namespace.
- Ironclaw preExec initializes PostgreSQL 18 + pgvector in embedded mode; external/sidecar modes source a private mounted DB env file, then set `IRONCLAW_DATA_DIR` and persist `SECRETS_MASTER_KEY` in app data.

## HERMES AGENT CONTRACT

- Hermes package source is upstream flake output `hermes-agent.packages.${system}.default`; its `nixpkgs` input follows ocsb's root `nixpkgs`, and `flake.nix` overrides `pmPackages` (`node`, `ffmpeg`, `ripgrep`, `python`, `uv`) with root `nixpkgs` packages while keeping build-only `pnpm` pinned to upstream (bypassing upstream's `patchelf` 0.19.2 patch when `pkgs.patchelf.version != "0.19.2"`). Do NOT import/evaluate upstream `nixosModules.default` into ocsb modules.
- Wrapper binary is `ocsb-hermes`; flake package alias is `hermes-agent-sandbox`.
- Default persist dir is `~/.cache/ocsb/hermes-agent/`; override via `OCSB_HERMES_AGENT_PERSIST_DIR` or `--persist-dir`.
- Wrapper must `cd "$PERSIST_DIR/home"` before launching the inner sandbox and export `OCSB_STATE_BASE_DIR="$PERSIST_DIR/state"`, so direct workspace maps `$PERSIST_DIR/home` to `/home/sandbox`; do not create a separate persist `workspace/` tree.
- Hermes API/provider secrets are delivered via private env file (`$PERSIST_DIR/state/hermes-agent-api-keys.env`, 0600, atomic temp+mv) mounted read-only into sandbox; automatic capture is limited to a curated Hermes/provider allowlist, while extra secret-like names require explicit `--env NAME[=VALUE]`. Secret names must not be forwarded as inner `--env` argv or retained in `OCSB_FORWARD_ENV`.
- `--api-keys-env-file FILE` uses caller-provided readable file as-is (read-only mount, no rewrite), surfaced in sandbox through `OCSB_HERMES_AGENT_API_KEYS_ENV_FILE`.
- Wrapper-reserved env names (`OCSB_HERMES_AGENT_PERSIST_DIR`, `OCSB_HERMES_AGENT_API_KEYS_ENV_FILE`, `OCSB_HERMES_NO_GATEWAY`, `HERMES_HOME`, `TERMINAL_CWD`) must be rejected for `--env ...` with error text mentioning “reserved for the Hermes Agent wrapper”.
- Hermes template runs as non-root, sets `HERMES_HOME=/home/sandbox/.hermes`, `TERMINAL_CWD=/home/sandbox`, initializes minimal config only when absent, and has no DB/Postgres/sidecar behavior.
- Hermes network mode is host (`network.enable = null`) because Hermes runs non-root while filtered slirp currently needs uid 0 inside the user namespace. Workspace strategy is direct on `/home/sandbox`.
- CI builds `.#packages.x86_64-linux.hermes-agent-sandbox` on master/workflow_dispatch and pushes its closure to Cachix.

## DEPENDENCY UPDATE PROCEDURES

All Nix operations run via `wsl -d nixos` on this dev machine. External app packages (Hermes, Ironclaw) are NOT built locally — only `nix flake check --no-build` + `nix build .#packages.x86_64-linux.default` are used for local validation.

### Update nixpkgs

```
nix flake lock --update-input nixpkgs
nix flake check --no-build
nix build .#packages.x86_64-linux.default
```

### Update hermes-agent

1. Find latest tag on `github:NousResearch/hermes-agent` releases (format: `vYYYY.M.DD`).
2. Update `flake.nix`: `hermes-agent.url` → new tag.
3. Sync `scripts/hermes-wrapper.nix`:
   - `is_default_hermes_api_key_env_name()` must include ALL `api_key_env_vars` from upstream `hermes_cli/auth.py:PROVIDER_REGISTRY`. Check for new providers every upgrade.
   - `is_hermes_secret_like_env_name()` glob patterns (`*_API_KEY|*_AUTH_TOKEN|*_ACCESS_TOKEN|*_TOKEN`) should already cover new entries; verify.
4. `nix flake lock --update-input hermes-agent`
5. `nix flake check --no-build` → verify `hermes-agent-<version>.drv` in output.
6. `nix build .#packages.x86_64-linux.default`

Do NOT add Ironclaw-style version retention/arch variants to Hermes. Hermes uses a single `hermes-agent` input; users pin specific versions via `--override-input`.

### Update ironclaw

Ironclaw uses source inputs (not flake: `flake = false`), a nested package builder (`pkgs/ironclaw.nix`), and a version retention matrix. Follow these steps:

1. Find latest tag on `github:nearai/ironclaw` releases (format: `ironclaw-vX.Y.Z`).
2. Apply retention policy (documented in `flake.nix` comments):
   - Keep two `0.<minor>` series.
   - Keep two releases for the newest series, one for older series.
   - Drop anything outside these two series.
3. Update `flake.nix`:
   - `ironclaw-src` → new tag.
   - Pin the old `ironclaw-src` commit as a new `ironclaw-src-vX_Y_Z` input.
   - Remove dropped version inputs.
   - Update `ironclawVersionSeries` list to match new retention.
   - Update `expectedRetention` in `ironclaw-retention-policy` check.
4. Update `.github/workflows/ci.yml`: `ironclaw-build` job matrix → new version slugs.
5. Update `README.md`: quick-start table, 快速启动 section, 持久化路径 examples, arch variant examples.
6. `nix flake lock --update-input ironclaw-src`
7. `nix flake check --no-build` → verify new + retained version derivations appear, dropped versions are absent, retention check passes.
8. `nix build .#packages.x86_64-linux.default`
9. If `nix flake check` fails with a hash mismatch for a new git dep (from `cargoLock.outputHashes`), add the hash to `pkgs/ironclaw.nix:allOutputHashes`. The filtering logic auto-drops unmatched entries, so only the missing crate needs adding.

The template (`templates/ironclaw.nix`) and wrapper (`scripts/ironclaw-wrapper.nix`) should NOT need changes unless upstream breaks the binary path (`bin/ironclaw`), env contract, or DB setup (PostgreSQL version, `SECRETS_MASTER_KEY`, etc). Check the upstream release notes for breaking changes before proceeding.

## CONVENTIONS

- Commit messages are English semantic style: `fix(sandbox): ...`, `docs(sandbox): ...`, `test(sandbox): ...`.
- Git commands in this environment require `GIT_MASTER=1`.
- Shell examples in repo docs are Linux/bash-facing; local automation in this workspace runs under PowerShell.
- Prefer state outside the project tree; `.ocsb/<workspace>` is a marker/strategy workspace area, not the full implementation state.
- `chmod_tree_dirs_writable` intentionally chmods directories only. Do not recursively chmod read-only Nix store files.

## ANTI-PATTERNS

- Do not put `/nix/store` on overlayfs: root-owned lower + unprivileged userns copy-up causes ownership/permission failures.
- Do not claim Podman/systemd-nspawn overlay or filtered-network parity unless covered by tests.
- Do not make Ironclaw state depend on cwd or project hash.
- Do not remove legacy layout cleanup without replacing tests.
- Do not split implementation changes from their shell regression tests when committing.
- Do not install local tooling just to run checks; use existing Nix/dev tools or remote Linux verification.
- Do not add Ironclaw-style DB/sidecar/version/arch complexity to Hermes support.
- Do not compile external application payloads during local development: Hermes Agent, Ironclaw, retained Ironclaw versions, arch variants, or similar upstream programs. Focus local validation on ocsb itself: `nix flake check --no-build`, `nix build .#packages.x86_64-linux.default`, script syntax checks, wrapper source inspection, and tests that do not trigger external package builds. External app builds belong on CI/Cachix, not local dev.

## VERIFICATION GATES

Local ocsb verification only:

```bash
nix flake check --no-build
nix build .#packages.x86_64-linux.default
bash tests/test_wrapper.sh ./result/bin/ocsb
bash tests/test_backend.sh .
bash tests/test_binpath.sh .
bash tests/test_git_worktree.sh ./result/bin/ocsb
bash tests/test_btrfs.sh ./result/bin/ocsb     # may SKIP without btrfs perms

nix build .#checks.x86_64-linux.net-test
nix build .#checks.x86_64-linux.dual-layer-test
```

External app wrapper checks are CI/Cachix responsibilities, or can run only against an already-built wrapper supplied outside local development. Do not run these `nix build` commands locally while developing ocsb:

```bash
nix build .#hermes-agent-sandbox
bash tests/test_hermes_agent.sh ./result/bin/ocsb-hermes

nix build .#ironclaw-sandbox
bash tests/test_ironclaw.sh ./result/bin/ocsb-ironclaw
```

For Ironclaw arch-specific validation, build the matching output, e.g. `.#ironclaw-sandbox_x86_64_v3`, then run `tests/test_ironclaw.sh` against its wrapper.
