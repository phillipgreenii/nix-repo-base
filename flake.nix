{
  description = "Shared Nix infrastructure: bash-builders, dev-env helpers, module helpers, CI workflows";

  nixConfig = {
    extra-substituters = [
      "https://cache.numtide.com"
      "https://cache.flox.dev"
    ];
    extra-trusted-public-keys = [
      "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
      "flox-cache-public-1:7F4OyH7ZCnFhcze3fJdfyXYLQw/aV7GEed86nQ7IsOs="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-26.11";
    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";
    git-hooks.url = "github:cachix/git-hooks.nix";
    git-hooks.inputs.nixpkgs.follows = "nixpkgs";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    # Used only by pg-go-mutate-tui-integration-tests (real bd). Never an input that
    # points at another workspace repo: pn derives repo edges from flake input URLs.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    gomod2nix = {
      url = "github:nix-community/gomod2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # uv2nix ecosystem (ADR 0022 spike, bead pg2-r4cfy) — lock-driven Python builds.
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs = {
        pyproject-nix.follows = "pyproject-nix";
        nixpkgs.follows = "nixpkgs";
      };
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs = {
        pyproject-nix.follows = "pyproject-nix";
        uv2nix.follows = "uv2nix";
        nixpkgs.follows = "nixpkgs";
      };
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        (import ./flake-modules/pre-commit.nix inputs)
        ./flake-modules/devshell.nix
        ./flake-modules/checks.nix
        ./flake-modules/alert-contract.nix
        ./tests/alert-contract/module.nix
        ./flake-modules/alert-host-sleep.nix
        # Base's own alert rules under the host-sleep check: the native pg-go-mutate-tui rule file and
        # its promtool cases (the contract checks over the same file are set in tests/alert-contract).
        {
          phillipgreenii.alertHostSleep = {
            repo = "nix-repo-base";
            prometheusRuleFiles = [ ./modules/pg-go-mutate/pg-go-mutate-tui/alerting/rules.yaml ];
            testRoots = [ ./modules/pg-go-mutate/pg-go-mutate-tui/alerting/tests ];
          };
        }
        (import ./flake-modules/overlays/gomod2nix.nix inputs)
        ./flake-modules/overlays/cmux.nix
      ];

      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];

      # phillipgreenii.{src, pre-commit.src} default to inputs.self via the
      # checks and pre-commit modules; no explicit settings needed here.

      # Per-clone hook bundle (pg2-pla9d, design spec
      # docs/superpowers/specs/2026-10-01-per-clone-hook-bundle-design.md,
      # section 7.2 step 2): repo-base is cut over from the commit-time shim
      # experiment (pg2-z19ad, ADR 0029, removed by ADR 0032) to the bundle.
      # The shim's committed hook directory is deleted; `nix run .#install-pre-commit-hooks` in the
      # canonical clone roots the bundle (the operator then points
      # core.hooksPath at the absolute <repo>/.git/hooks). `bundle.enable` now
      # defaults to true; the explicit line is kept as documentation.
      phillipgreenii.pre-commit = {
        bundle.enable = true;
        hookKinds.run-unit-tests = "check";
        hookKinds.trimpath-safe-go = "check";
        stampPaths = [
          "flake-modules/pre-commit.nix"
          "modules/pg-git-check-identity"
          "modules/pg-check-grafana-alert-uids"
          "scripts/check-trimpath-safe-go.sh"
        ];
        # Drift guard (plan Task 22): fails on a hook-machinery regression outside
        # the explicit, reasoned allowlist.
        driftGuard = {
          enable = true;
          allowlist = import ./nix/hook-drift-allowlist.nix;
        };
      };

      # prek rewiring (design spec
      # docs/superpowers/specs/2026-08-24-pg-test-runner-design.md, section 3;
      # bead pg2-lxz3o, workstream 5). This REPLACES the former
      # `golangci-lint-prepush` hook (bead pg2-9xo3), which ran `nix build`
      # from a `pre-push` git hook -- exactly what the amended HK-2 ruling
      # (spec section 5; see also the rewritten NOTE in
      # flake-modules/pre-commit.nix) now forbids, regardless of stage. The
      # hermetic Go-lint checks that hook reused (checks.pn-golangci /
      # checks.pjira-golangci, via lib/go-builders.nix `mkGoLint`) are
      # untouched by this removal -- only the git-hook wrapper around them is
      # gone; they remain reachable via `nix flake check` / `nix build`.
      #
      # Function form (pkgs -> hooks) so the runner-presence probe below
      # follows the committing machine's own PATH/system, mirroring the
      # removed hook's own rationale.
      phillipgreenii.pre-commit.extraHooks = pkgs: {
        run-unit-tests = {
          enable = true;
          name = "unit tests (changed projects)";
          # entry is a small wrapper script (spec section 3): inside the
          # sandboxed `checks.pre-commit` derivation -- detected via the
          # SANCTIONED positive indicator NIX_BUILD_TOP (ADR 0024: "nix sets
          # it only inside a builder"; the design spec also names
          # IN_NIX_BUILD, which does not appear anywhere in this repo's
          # conventions as an actual nix-set variable -- modules/pn and ADR
          # 0024 both key on NIX_BUILD_TOP alone -- so it is checked too as a
          # harmless no-op belt-and-suspenders, but NIX_BUILD_TOP is what
          # actually fires) -- the hermetic checks.* tier already covers
          # every project's unit tests directly against source there, so
          # this prints a skip notice and exits 0 rather than re-running
          # them. Outside the sandbox it execs pg-test-runner against this
          # repo's OWN rendered config, threaded via the
          # packages.pg-test-runner-repo-config export below -- the exact
          # same pgTestRunnerRepoConfigJson derivation the
          # pg-test-runner-repo-config-ignores-bash-builders-tests check
          # exercises, referenced rather than re-rendered here. The runner
          # itself is resolved from the committer's PATH via `command -v`,
          # never hardcoded to a /nix/store path: a prek hook's `entry` runs
          # in the committer's actual shell PATH, not through this flake's
          # own `pkgs`, and only the CONFIG is a static per-repo artifact
          # safe to pin via Nix interpolation (spec section 3). A MISSING
          # pg-test-runner MUST fail loudly, never silently skip -- an
          # absence-keyed skip would let any PATH breakage no-op the only
          # commit-time test gate, which this workspace treats as hook
          # bypassing. The wrapper also carries a core.worktree tripwire
          # (bead pg2-4c4nv): it fails loudly if the shared .git/config's
          # core.worktree changes while the tests run. Its source lives in
          # nix/run-unit-tests-wrapper.nix and is exercised by
          # checks.<system>.run-unit-tests-core-worktree-tripwire.
          entry = "${import ./nix/run-unit-tests-wrapper.nix {
            inherit pkgs;
            configPath = self.packages.${pkgs.stdenv.hostPlatform.system}.pg-test-runner-repo-config;
          }}";
          pass_filenames = true;
          require_serial = true;
        };

        # Keep Go code working under -trimpath, which rewrites recorded source
        # paths to <import path>/<file>.go and leaves the compiled-in GOROOT
        # empty: a Go file MUST NOT derive a path from runtime.Caller,
        # runtime.Callers, CallersFrames or a frame's File, nor call
        # importer.Default (it finds go under GOROOT), unless the line ends with
        # `// trimpath-ok: <reason>`. Helpers resolve files from the working
        # directory, go:embed them or build by import path instead. Every Go
        # file counts, whatever its build tags, because the smoke tier that
        # would expose a break does not run at commit. The logic lives in
        # scripts/check-trimpath-safe-go.sh (a whole-tree run with no file
        # arguments); its regression guard is tests/check-trimpath-safe-go.bats.
        # A per-repo extraHooks entry, not the base hook set, so it does not run
        # in consumers (nix-agent-support carries its own copy of the script).
        # Pure text scan (bash, grep, find, xargs), so it also runs inside the
        # nix sandbox.
        trimpath-safe-go = {
          enable = true;
          name = "trimpath-safe-go";
          description = "flag a Go path or GOROOT lookup from compiled-in data (runtime.Caller, CallersFrames, importer.Default) that breaks under -trimpath";
          entry = "${
            pkgs.writeShellApplication {
              name = "trimpath-safe-go-hook";
              runtimeInputs = [
                pkgs.coreutils
                pkgs.findutils
                pkgs.gnugrep
                pkgs.gnused
              ];
              text = ''
                exec bash ${./scripts/check-trimpath-safe-go.sh} "$@"
              '';
            }
          }/bin/trimpath-safe-go-hook";
          language = "system";
          files = "\\.go$";
          pass_filenames = true;
        };
      };

      perSystem =
        {
          pkgs,
          system,
          checksHelpers,
          ...
        }:
        let
          inherit (pkgs) lib;
          inherit ((import ./nix/packages.nix { })) mkClaudeMarketplaceBuilders;
          bashBuilders = (import ./nix/packages.nix { }).mkBashBuilders {
            inherit pkgs self;
            inherit (pkgs) lib;
          };
          ulScripts = import ./modules/ul/scripts.nix {
            inherit pkgs bashBuilders;
            inherit (self.packages.${system}) update-locks-lib;
          };
          # pnwf (workforest work-cycle) module: the shared pnwf-lib
          # primitives plus the `pnwf` command itself — all subcommands
          # (resolve/repos/stage/fork-preflight/land-plan/cleanup/status/
          # sync-fetch) are implemented (bead pg2-xs5cj) — plus `wsplan`, the
          # read-only Stage A land-plan emitter, a SECOND independent command
          # in the same module (bead pg2-wjt8k.3).
          #
          # `pn` is threaded in from self.packages (mirroring ulScripts just
          # above), because `wsplan` shells `pn workspace info --json` for the
          # set directory. It MUST NOT come off `pkgs`: nixpkgs has no `pn`
          # attribute, and overlays.default — the only thing that surfaces one
          # — is exported for consumers and never applied to this flake's own
          # pkgs. There is no recursion hazard: packages.pn does not depend on
          # pnwfScripts, and nix attrset values are lazy per attribute.
          pnwfScripts = import ./modules/pnwf/scripts.nix {
            inherit pkgs bashBuilders;
            inherit (self.packages.${system}) pn;
          };
          # pg-go-mutate (Go mutation-testing diagnostic) module: the shared
          # pg-go-mutate-lib primitives plus the `pg-go-mutate` command itself.
          # No extra threaded package (unlike pnwfScripts' `pn`): the engine
          # (pkgs.phillipgreenii.gomu) is bound only in the home-manager module,
          # at wrap time in a CONSUMER's pkgs — never here. This flake's own
          # pkgs applies only overlays.gomod2nix, and overlays.default (the
          # only thing that would surface phillipgreenii.gomu) is exported for
          # consumers and never applied to this flake's own pkgs.
          pgGoMutateScripts = import ./modules/pg-go-mutate/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # pg-test-runner (label-driven direct test runner) module: the
          # data-driven engine + its default configuration registry (spec
          # section 2.1). No extra threaded package -- it resolves every
          # language tool from PATH only (section 2.5).
          pgTestRunnerScripts = import ./modules/pg-test-runner/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # pg-hooks (per-clone hook bundle): the shared library, the stub
          # template and the bundle's stage runner. Consumed by the
          # pre-commit flake-module's bundle output and the installer in later
          # tasks of the program (bead pg2-pla9d); this binding only builds and
          # tests them.
          pgHooksScripts = import ./modules/pg-hooks/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # gogate: sequential Go validation gate (gofmt -l, go build, go vet,
          # go test) with fixed output truncation. No extra threaded package
          # and no engine to bind -- go/gofmt resolve from the ambient PATH
          # only (mirrors pg-test-runner's language-tool resolution rule).
          gogateScripts = import ./modules/gogate/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # pg-tempo-search: Tempo /api/search that always sets start and end,
          # slices the range, splits truncated slices and merges the traces
          # (bead pg2-sdbhh4.15). curl, jq and coreutils come from its own
          # runtimeDeps; no extra threaded package.
          pgTempoSearchScripts = import ./modules/pg-tempo-search/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # pg-git-check-identity: rejects a commit whose author or
          # committer identity looks like a test/placeholder account. No
          # extra threaded package -- it resolves identity via `git var`
          # only. Consumed two ways: (1) surfaced as pkgs.pg-git-check-
          # identity via overlays.default, for phillipgreenii-nix-personal's
          # GLOBAL home-manager pre-commit hook (any repo on the machine);
          # (2) built independently, self-contained, directly inside
          # flake-modules/pre-commit.nix's own perSystem (see there) for the
          # shared BASE pre-commit hook set every consumer of that
          # flakeModule gets for free -- deliberately NOT wired through this
          # binding, since a consumer's own perSystem pkgs may not have
          # overlays.default applied (this repo's own perSystem pkgs
          # doesn't either; see pgTestRunnerScripts et al. above).
          pgGitCheckIdentityScripts = import ./modules/pg-git-check-identity/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # pg-check-grafana-alert-uids: the check-grafana-alert-uids prek hook's
          # script (bead pg2-hlxmkk). Wired only through flake-modules/pre-commit.nix
          # (self-contained there); bound here for its bats check and the
          # real-bundle check pg-hooks-grafana-alert-uids-real-tools.
          # pg-reconcile-repo: the reconcile-repo skill diverged procedure (rebase in a
          # worktree, swap the primary branch by compare-and-swap). Nothing threaded in.
          pgReconcileRepoScripts = import ./modules/pg-reconcile-repo/scripts.nix {
            inherit pkgs bashBuilders;
          };
          pgCheckGrafanaAlertUidsScripts = import ./modules/pg-check-grafana-alert-uids/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # lint-grafana-dashboards: the shared Grafana dashboard JSON lint (bead
          # pg2-rkgr6e). Not a prek hook; exported as a package so the dashboard
          # packages in other repos wire it into their own checks.
          lintGrafanaDashboardsScripts = import ./modules/lint-grafana-dashboards/scripts.nix {
            inherit pkgs bashBuilders;
          };
          # This repo's OWN repo-specific pg-test-runner configuration: the
          # shared default registry (modules/pg-test-runner/config.nix) plus
          # an `ignore` entry for lib/bash-builders-tests/ -- the mkBashBuilders
          # framework's own bats-suite fixtures (sample-cmd/, sample-lib/, ...),
          # whose tests/*.bats exist to be driven by lib/bash-builders-tests's
          # own check derivations (specific env vars, SCRIPTS_DIR/LIB_PATH
          # wiring), never to be run standalone by pg-test-runner as if they
          # were ordinary unit-tested projects. Not yet threaded into a prek
          # hook (workstream 5, a separate bead) -- this is the config
          # artifact + regression check that workstream depends on, plus
          # proof it actually keeps pg-test-runner off that directory (bead
          # pg2-jcqar acceptance criterion 4).
          pgTestRunnerRepoConfig = (import ./modules/pg-test-runner/config.nix) // {
            ignore = (import ./modules/pg-test-runner/config.nix).ignore ++ [
              "lib/bash-builders-tests/"
            ];
          };
          pgTestRunnerRepoConfigJson =
            (pkgs.formats.json { }).generate "pg-test-runner-repo-config.json"
              pgTestRunnerRepoConfig;
          # Go builders (mkGoApp / mkGoBinary / mkGoLint) over the gomod2nix engine.
          goBuilders = import ./lib/go-builders.nix { inherit pkgs self; };
          # Pattern-B (local `replace => ../sibling`) fixture source shared by the
          # go-builders-patternb-* checks below. base ships no Pattern-B module of
          # its own, so this dep-free fixture is what gives base's OWN flake check
          # coverage of the local-replace path that mkGoLint/mkGoTest's modRoot
          # forwarding depends on (bead pg2-sjxhy). Rooted at the parent so the
          # `replace => ../modb` sibling lives in the same store tree, mirroring the
          # real Pattern-B packages (e.g. agent-support's ccpool).
          goPatternBFixtureFileset = lib.fileset.unions [
            ./lib/tests/fixtures/patternb/moda
            ./lib/tests/fixtures/patternb/modb
          ];
          goPatternBFixtureSrcOf =
            fileset:
            lib.fileset.toSource {
              root = ./lib/tests/fixtures/patternb;
              inherit fileset;
            };
          goPatternBFixtureSrc = goPatternBFixtureSrcOf goPatternBFixtureFileset;
          # Pattern-B mkGoApp over a given fixture source: the shape the Go cache
          # env checks (go-builders-cache-env*, ADR 0031) probe. moda's committed
          # gomod2nix.toml carries cachePackages mixing a local-replace root
          # (example.com/modb) with a real dependency (github.com/spf13/pflag).
          goPatternBCacheApp =
            src:
            goBuilders.mkGoApp {
              pname = "patternb-cache-fixture";
              inherit src;
              modRoot = "moda";
              gomod2nixToml = ./lib/tests/fixtures/patternb/moda/gomod2nix.toml;
              subPackages = [ "." ];
            };
        in
        {
          _module.args.pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [ self.overlays.gomod2nix ];
          };

          # Pinned bats + parallel in the devShell so the local bats test-loop
          # (e.g. the pnwf suites, `bats --jobs 8 tests/`) runs from these pinned
          # deps instead of a cold `nix run nixpkgs#bats` re-eval on every run, and
          # so `bats --jobs` has the GNU parallel it requires (bead pg2-nh1t3).
          phillipgreenii.devshell.extraInputs = [
            pkgs.bats
            pkgs.parallel
          ];

          packages = {
            # Alert contract checks C1-C8, X1-X5 and the shared log-rule harness.
            alert-contract-check = import ./modules/alert-contract-check { inherit pkgs; };

            # Packaged shared bash lib. Consumed by determine-ul-lib-dir and
            # referenced via flake input by external consumers of update-locks tooling.
            update-locks-lib = pkgs.runCommand "update-locks-lib" { } ''
              mkdir -p $out/lib/scripts
              cp ${./lib/scripts/update-locks-lib.bash} $out/lib/scripts/update-locks-lib.bash
              cp ${./lib/scripts/update-cache-lib.bash} $out/lib/scripts/update-cache-lib.bash
              cp ${./lib/scripts/update-action-pins-lib.bash} $out/lib/scripts/update-action-pins-lib.bash
            '';

            # git-fixture-harness: shared hermetic-by-construction bats
            # git-fixture test harness (design: pg2-gucfd, 2026-08-29;
            # epic: pg2-ljn47). Referenced via flake input by bats suites in
            # OTHER repos migrating off per-suite GIT_DIR-family env
            # scrubbing (pg2-31f13, pg2-whgx5, pg2-vn1nk); mirrors how
            # update-locks-lib above is packaged for cross-repo consumption.
            git-fixture-harness = pkgs.runCommand "git-fixture-harness" { } ''
              mkdir -p $out/lib/scripts
              cp ${./lib/scripts/git-fixture-harness.bash} $out/lib/scripts/git-fixture-harness.bash
            '';

            # Update-locks resolver
            determine-ul-lib-dir = ulScripts.determine-ul-lib-dir.script;

            # Fail-closed pinned nix-repo-base ref resolver for consumer update-locks.sh
            # (bead pg2-sdmk0y).
            resolve-nrb-ref = ulScripts.resolve-nrb-ref.script;

            # pnwf: deterministic helper for the workforest work-cycle.
            pnwf = pnwfScripts.pnwf.script;

            # wsplan: read-only land-plan emitter (Stage A of `land`). This
            # export is what makes it a real public command: flake.nix consumes
            # only pnwfScripts.checks plus explicit per-package attrs — never
            # pnwfScripts.packages — so without it the command reaches nobody.
            wsplan = pnwfScripts.wsplan.script;

            # pn Go binary (single tool replacing the former pn-* bash scripts).
            pn = pkgs.callPackage ./modules/pn { inherit self; };

            # pn-workspace-toml-enforce: a separate, internal entrypoint in the
            # same Go module as pn. It reuses internal/workspace serialization to
            # enforce the two nix-owned pn-workspace.toml keys ([workspace].id +
            # [hooks.apply].post). Consumed by phillipg-nix-ziprecruiter's
            # pn-workspace-toml home-manager activation. See docs/adr/0017.
            pn-workspace-toml-enforce = pkgs.callPackage ./modules/pn/enforce-toml.nix { inherit self; };

            # pjira Go binary (generic Atlassian Jira access tool).
            pjira = pkgs.callPackage ./modules/jira { inherit self; };

            # pg-nix-log-wrapped: sibling Go module (own go.mod) that runs a nix
            # command unchanged and tails its json-log-path stream into OTel
            # spans and delta metrics. NOT a second cmd/ inside modules/pn (that
            # would break lib.getExe pkgs.pn); pn consumes only its binary path.
            # Surfaced through overlays.default as pkgs.pg-nix-log-wrapped. ADR 0030.
            pg-nix-log-wrapped = pkgs.callPackage ./modules/pg-nix-log-wrapped { inherit self; };

            # pg-nix-shim: bin/nix and bin/darwin-rebuild symlinks onto the one
            # pg-nix-log-wrapped binary (no second build). Surfaced through
            # overlays.default as pkgs.pg-nix-shim. Deliberately NOT part of
            # pkgs.pg-nix-log-wrapped or homeModules.pn's unconditional install.
            pg-nix-shim = pkgs.callPackage ./modules/pg-nix-shim {
              pg-nix-log-wrapped = self.packages.${system}.pg-nix-log-wrapped;
            };

            # pg-go-mutate: reports which assertions a Go package's tests are
            # missing (bash CLI wrapping the pinned gomu mutation engine).
            # Mirrors how pnwf/wsplan expose their module's script above.
            pg-go-mutate = pgGoMutateScripts.pg-go-mutate.script;

            # pg-go-mutate-tui: interactive, file-granular resumable
            # mutation-testing TUI Go binary -- the sole orchestrator for
            # unattended/multi-package mutation sweeps.
            pg-go-mutate-tui = pkgs.callPackage ./modules/pg-go-mutate/pg-go-mutate-tui { inherit self; };

            # pg-test-runner: label-driven, nix-free-at-runtime direct test
            # runner (spec docs/superpowers/specs/2026-08-24-pg-test-runner-design.md).
            pg-test-runner = pgTestRunnerScripts.pg-test-runner.script;

            # pg-hooks: inspect and run the per-clone hook bundle (status, list,
            # explain, run). Per-clone hook bundle program, bead pg2-pla9d.
            pg-hooks = pgHooksScripts.pg-hooks.script;

            # pre-commit-fix: the second name for `pg-hooks fix` (its own tiny
            # wrapper: agents and tool approvers match commands by exact name).
            pre-commit-fix = pgHooksScripts.pre-commit-fix.script;

            # pre-land-eval: the eval-only pre-land check (evaluates a repo's
            # flake checks/packages/devShells at a commit; docs/hooks.md).
            pre-land-eval = pgHooksScripts.pre-land-eval.script;

            # gogate: sequential Go validation gate (fmt/build/vet/test) with
            # fixed output truncation and a machine-readable PASS/FAIL verdict.
            gogate = gogateScripts.gogate.script;

            # pg-tempo-search: Tempo /api/search with an always-explicit
            # start/end window (sliced, split at the limit, merged).
            pg-tempo-search = pgTempoSearchScripts.pg-tempo-search.script;

            # pg-git-check-identity: rejects a commit whose author or
            # committer identity looks like a test/placeholder account.
            # Surfaced here so overlays.default (below) can expose it as
            # pkgs.pg-git-check-identity.
            pg-git-check-identity = pgGitCheckIdentityScripts.pg-git-check-identity.script;

            # pg-reconcile-repo: rebase-in-worktree plus compare-and-swap of the
            # canonical clone primary branch (reconcile-repo skill).
            pg-reconcile-repo = pgReconcileRepoScripts.pg-reconcile-repo.script;

            # lint-grafana-dashboards: shared dashboard JSON lint; consumers read
            # phillipgreenii-nix-base.packages.${system}.lint-grafana-dashboards.
            lint-grafana-dashboards = lintGrafanaDashboardsScripts.lint-grafana-dashboards.script;

            # This repo's own rendered pg-test-runner config (pgTestRunnerRepoConfig
            # above), exposed as a package SOLELY so the `run-unit-tests` prek hook
            # (phillipgreenii.pre-commit.extraHooks, top-level in this file) can
            # reference this EXACT derivation via `self.packages.${system}` --
            # extraHooks is a top-level (non-perSystem) option, so it cannot see
            # this `let` binding directly. Also exercised by the
            # pg-test-runner-repo-config-ignores-bash-builders-tests check below.
            pg-test-runner-repo-config = pgTestRunnerRepoConfigJson;

            # This repo's own Claude Code marketplace, bundled into the store with
            # content-derived per-plugin version stamping. Identity:
            # phillipg-nix-repo-base-marketplace-local. The fileset is NARROWED to
            # just the marketplace manifest + plugin dirs (NOT ./.) to avoid closure
            # bloat and re-realize on unrelated edits. See ADR-0010 +
            # docs/claude-marketplaces.md.
            phillipg-nix-repo-base-marketplace =
              (mkClaudeMarketplaceBuilders { inherit pkgs lib; }).mkClaudeMarketplace
                {
                  src = lib.fileset.toSource {
                    root = ./.;
                    fileset = lib.fileset.unions [
                      ./.claude-plugin/marketplace.json
                      ./pn-workspace-rules
                      ./capability-model
                    ];
                  };
                };
          };

          # Opt-in runner for the real-tool conflict-rule suite of .pg-git-lander.toml
          # (type:integration: real pg-git-lander, git, `nix flake lock`/`update` and
          # `go mod tidy` against throwaway fixture repos), so it cannot be a sandboxed
          # checks.* entry and the unit tier and pre-land never select it. Run it with
          # `nix run .#pg-git-lander-conflict-rules-tests` from the checkout root; the
          # machine's `pg-git-lander` and `nix` must be on PATH (the suite fails loudly
          # when either is missing).
          apps.pg-git-lander-conflict-rules-tests = {
            type = "app";
            program = "${
              pkgs.writeShellApplication {
                name = "pg-git-lander-conflict-rules-tests";
                runtimeInputs = [
                  pkgs.bats
                  pkgs.jq
                  pkgs.git
                  pkgs.go
                  pkgs.zip
                  pkgs.gawk
                  pkgs.coreutils
                ];
                text = ''
                  root="''${REPO_ROOT:-$PWD}"
                  if [ ! -f "$root/tests/pg-git-lander-conflict-rules.bats" ]; then
                    echo "run from the checkout root (or set REPO_ROOT)" >&2
                    exit 2
                  fi
                  export GFH_LIB="''${GFH_LIB:-${./lib/scripts/git-fixture-harness.bash}}"
                  exec bats --filter-tags type:integration "$root/tests/pg-git-lander-conflict-rules.bats" "$@"
                '';
              }
            }/bin/pg-git-lander-conflict-rules-tests";
          };

          # Opt-in integration / end-to-end / load suites (ADR 0024): buildable by
          # name, e.g. `nix build .#integration-checks.pn-smoke-tests`, but NOT
          # under `checks`, so a plain `nix flake check` neither builds nor
          # recursively evaluates them (`nix flake check` does not descend into
          # legacyPackages). Operator ruling (Phillip, 2026-11-18): "there isn't
          # supposed to be integration or load tests as part of nix flake check".
          legacyPackages.integration-checks = {
            # Smoke (end-to-end scenario) gate for pn: the SAME `go test ./...` as
            # pn-go-tests but with `-tags smoke`, which is the only way the
            # internal/workspace/smoke suite compiles or runs at all.
            #
            # The suite is behind `//go:build smoke`, so plain `go test ./...`
            # excludes it, and a build tag that nothing ever sets is
            # indistinguishable from deleted code (ADR 0024). It had rotted for a
            # month unrun: the TOFU hook trust gate (ADR 0019) broke four
            # scenarios (S18/S19/S29/S36), and S33/S33b asserted the inverse of
            # the contract ADR 0023 shipped. This output is the gate: a wrong
            # assertion makes `nix build .#integration-checks.pn-smoke-tests` fail.
            # It is opt-in because it is a 44-scenario end-to-end suite (it builds
            # the pn binary, forks bash, drives real git over file:// bare remotes
            # and real nix), so it MUST NOT run on every `nix flake check`.
            #
            # It is a SEPARATE derivation rather than `-tags smoke` folded into
            # pn-go-tests so its much larger environmental surface cannot take the
            # primary unit-test gate down with it. The overlap is the module's
            # non-smoke suite running twice (~11s).
            #
            # Dependencies, established empirically: git (file:// remotes only,
            # never the network), bash, and nix. nix is NOT optional:
            # `workspace lock` evaluates each repo's flake inputs, so dropping
            # pkgs.nix fails ~23 scenarios. Local nix evaluation works in the
            # sandbox; fetching an EXTERNAL flake input does not. Exactly one
            # scenario needs that, S23 (`nix fmt` on a generated flake with a
            # `nixpkgs` input), and it self-skips here via its `requires-network`
            # marker (smoke_test.go's networkAvailable probe), so it still runs
            # for a developer outside the sandbox.
            #
            # No scenario invokes the real darwin-rebuild, sudo, or any real
            # activation: `apply` builds as the user and runs its two root steps
            # through stand-in darwin-rebuild and sudo scripts that the scenario's
            # setup.sh puts first on PATH (S19, S36, S42, S44), against a fake
            # store directory.
            pn-smoke-tests = goBuilders.mkGoTest {
              pname = "pn-smoke";
              src = ./modules/pn;
              gomod2nixToml = ./modules/pn/gomod2nix.toml;
              testDeps = [
                pkgs.git
                pkgs.nix
                pkgs.bash
              ];
              testFlags = [
                "-tags"
                "smoke"
                "-count=1"
              ];
            };

            # Real-nix gate for pn: the six cmd/pn tests, plus the two internal/store tests in optimise_real_test.go (the sandbox has no taskpolicy), that run the host's real nix
            # (`flake_check_no_build_realnix_test.go`, `//go:build realnix`) are class B
            # (real external binary, seconds each), so they sit outside the unit gate
            # `pn-go-tests` and run here instead (ADR 0024: a build-tagged suite MUST
            # have its own gate, and an integration suite MUST NOT be under `checks`;
            # this one is opt-in: `nix build .#integration-checks.pn-realnix-tests`).
            # They need a working nix daemon, which a build sandbox lacks, so under `nix build` they self-skip via requireRealNix
            # (NIX_BUILD_TOP); the build proves the tagged files compile and vet, and a
            # developer or agent run outside the sandbox (`go test -tags realnix
            # ./cmd/pn`) executes them. .golangci.yml `run.build-tags` MUST list the tag.
            pn-realnix-tests = goBuilders.mkGoTest {
              pname = "pn-realnix";
              src = ./modules/pn;
              gomod2nixToml = ./modules/pn/gomod2nix.toml;
              testDeps = [
                pkgs.git
                pkgs.nix
                pkgs.bash
              ];
              testFlags = [
                "-tags"
                "realnix"
                "-count=1"
                "-run"
                "RealNix"
              ];
            };

            # Heavy real-git gate for pn's internal/workspace: the hook-bundle gate and
            # state-reader tests, the real-git rebase restore test and the doctor
            # convergence test (`*_integration_test.go`, `//go:build integration`) each
            # build real git fixtures and cost about a third of the package's unit time,
            # so they sit outside the unit gate `pn-go-tests` (ADR 0024: a build-tagged
            # suite MUST have its own gate, and an integration suite MUST NOT be under
            # `checks`); run on demand with
            # `nix build .#integration-checks.pn-workspace-integration-tests`. The
            # package's other tests still run in `pn-go-tests`.
            pn-workspace-integration-tests = goBuilders.mkGoTest {
              pname = "pn-workspace-integration";
              src = ./modules/pn;
              gomod2nixToml = ./modules/pn/gomod2nix.toml;
              testDeps = [
                pkgs.git
                pkgs.nix
                pkgs.bash
              ];
              testFlags = [
                "-tags"
                "integration"
                "-count=1"
                "-run"
                "TestInstallGate_|TestInstallSetHooks_|TestReadHookBundleState_|TestInstallHookUpToDate|TestRebase_RealGit_|TestDoctor_ConvergesAfterFix"
              ];
            };

            # Real-bd gate for pg-go-mutate-tui: the internal/beads tests that run a
            # real `bd init` (embedded dolt) in a throwaway git repo plus several bd
            # subprocesses (`realbd_test.go`, `//go:build integration`; about 10 s each
            # alone) are integration tests, so they sit outside the unit gate
            # `pg-go-mutate-tui-go-tests` and run here (ADR 0024) and
            # run only on demand: `nix build .#integration-checks.pg-go-mutate-tui-integration-tests`
            # (bd comes prebuilt from the nixpkgs-unstable binary cache, bd 1.3.4; operator
            # ruling, Phillip, 2026-11-19: "lets just use unstable bd and dolt everywhere").
            # The nixpkgs bd package wraps dolt onto PATH, so dolt is not listed. bd and git
            # MUST be on PATH or the tests skip. .golangci.yml `run.build-tags` MUST list the tag.
            pg-go-mutate-tui-integration-tests = goBuilders.mkGoTest {
              pname = "pg-go-mutate-tui-integration";
              src = ./modules/pg-go-mutate/pg-go-mutate-tui;
              gomod2nixToml = ./modules/pg-go-mutate/pg-go-mutate-tui/gomod2nix.toml;
              testDeps = [
                pkgs.git
                (import inputs.nixpkgs-unstable { inherit system; }).beads
              ];
              testFlags = [
                "-tags"
                "integration"
                "-count=1"
                "-run"
                "TestRealBD"
              ];
            };
          };

          checks = {
            # formatting, linting, consumer-input-alignment auto-contributed by checks module
            shellcheck = checksHelpers.shellcheck {
              scripts = [
                ./lib/scripts/update-locks-lib.bash
                ./lib/scripts/update-cache-lib.bash
                ./lib/scripts/update-action-pins-lib.bash
                ./lib/scripts/git-fixture-harness.bash
              ];
            };

            # Regression guard for the allowWarnings shellcheck helper (bead
            # pg2-ncyg5, commit 31a48ab). allowWarnings raises the reporting FLOOR
            # to `error` so warnings are tolerated while genuine ERRORS still fail.
            # The helper previously appended `|| true`, which swallowed EVERY
            # finding — errors included. A planted script carrying an ERROR-level
            # finding (SC2157) is fed to checksHelpers.shellcheck with
            # allowWarnings = true; the resulting helper derivation MUST fail to
            # build. We run the helper's OWN build command in an errexit subshell
            # and INVERT its exit status, so this check passes only when the helper
            # still fails on the error — pre-fix (`|| true`) it would have "passed"
            # the planted error, failing this check. The fixture is a generated
            # store path (pkgs.writeText), NOT a tracked .sh, so the repo-wide
            # treefmt/pre-commit shellcheck never sees the deliberate error.
            shellcheck-allowwarnings-errors-not-swallowed =
              let
                plantedError = pkgs.writeText "planted-shellcheck-error.sh" ''
                  #!/usr/bin/env bash
                  # SC2157 (severity=error): argument to -n is always true due to a
                  # literal string. A genuine ERROR-level finding, not a warning.
                  if [ -n foo ]; then
                    echo always
                  fi
                '';
                helperDrv = checksHelpers.shellcheck {
                  scripts = [ plantedError ];
                  allowWarnings = true;
                };
              in
              pkgs.runCommand "check-shellcheck-allowwarnings-errors-not-swallowed" { } ''
                # Keep errexit OFF out here so we can inspect the exit code; run the
                # helper's own build command in a subshell WITH errexit so its
                # shellcheck failure aborts before the helper's trailing `touch $out`.
                set +e
                (
                  set -e
                  ${helperDrv.buildCommand}
                )
                rc=$?
                set -e
                if [ "$rc" -eq 0 ]; then
                  echo "FAIL: checksHelpers.shellcheck allowWarnings=true PASSED a script with an ERROR-level finding — errors are being swallowed (regression of bead pg2-ncyg5)" >&2
                  exit 1
                fi
                echo "OK: allowWarnings=true still FAILS on ERROR-level shellcheck findings (helper exited $rc); errors are not swallowed"
                touch $out
              '';
            test-update-locks-lib = checksHelpers.testUpdateLocksLib { };

            # docs/hooks.md names must match the code (per-clone hook bundle, T14).
            # Each set the page documents is compared with the set the code defines:
            # the stage vocabulary (PGH_KNOWN_STAGES), the pg-hooks subcommands (the
            # dispatch `case`), the status states, and the exit codes (PGH_* in the
            # library, plus the never-branchable generic 1). The page's tables are
            # found by their header row, so prose and the entry-point table are free.
            docs-hooks-names-in-sync =
              pkgs.runCommand "check-docs-hooks-names-in-sync"
                {
                  nativeBuildInputs = [
                    pkgs.gawk
                    pkgs.gnused
                    pkgs.gnugrep
                    pkgs.coreutils
                    pkgs.diffutils
                  ];
                }
                ''
                  doc=${./docs/hooks.md}
                  cli=${./modules/pg-hooks/pg-hooks/pg-hooks.sh}
                  lib=${./modules/pg-hooks/lib/pg-hooks-lib.bash}

                  # table_rows <header prefix>: the data rows of the markdown table whose
                  # header row starts with the prefix (separator row dropped).
                  table_rows() {
                    awk -v hdr="$1" '
                      index($0, hdr) == 1 { on = 1; next }
                      on && $0 !~ /^\|/ { on = 0 }
                      on && $0 ~ /^\| *-/ { next }
                      on { print }
                    ' "$doc"
                  }

                  rc=0
                  # compare <label> <documented file> <code file>
                  compare() {
                    sort -u "$2" >"$2.s"
                    sort -u "$3" >"$3.s"
                    if [ ! -s "$2.s" ] || [ ! -s "$3.s" ]; then
                      echo "FAIL: $1: an empty set (documented: $(wc -l <"$2.s"), code: $(wc -l <"$3.s")); the table or the source marker moved" >&2
                      rc=1
                    elif ! diff -u --label "docs/hooks.md ($1)" --label "code ($1)" "$2.s" "$3.s" >&2; then
                      echo "FAIL: $1: docs/hooks.md and the code disagree (diff above)" >&2
                      rc=1
                    fi
                  }

                  table_rows '| Stage ' | sed -n 's/^| `\([a-z-]*\)`.*/\1/p' >doc-stages
                  grep '^PGH_KNOWN_STAGES=' "$cli" | sed 's/^[^"]*"\(.*\)"$/\1/' | tr ' ' '\n' >code-stages
                  compare "stages" doc-stages code-stages

                  table_rows '| Command ' | sed -n 's/^| `pg-hooks \([a-z-]*\).*/\1/p' >doc-cmds
                  sed -n 's/^\([a-z-]*\)) cmd_.*/\1/p' "$cli" >code-cmds
                  compare "subcommands" doc-cmds code-cmds

                  grep '^state=<' "$doc" | sed 's/^state=<\(.*\)>$/\1/' | tr '|' '\n' >doc-states
                  sed -n 's/^ *state=\([a-z][a-z-]*\)$/\1/p' "$cli" >code-states
                  compare "status states" doc-states code-states

                  # The hooks= key (what the git hook stub does for each state): the
                  # documented values against the values cmd_status assigns.
                  table_rows '| `hooks=` ' | sed -n 's#^| `\([a-z/]*\)`.*#\1#p' >doc-hooks
                  sed -n 's#^ *hooks=\([a-z/]*\)$#\1#p' "$cli" >code-hooks
                  compare "hooks= values" doc-hooks code-hooks
                  # Every documented state must appear in the hooks= table.
                  table_rows '| `hooks=` ' | sed -n 's#^| `[a-z/]*` *| [^|]*| *\([^|]*\)|$#\1#p' \
                    | tr ',' '\n' | sed 's/^ *//; s/ .*//; s/`//g' | grep -v '^$' >doc-hooks-states
                  compare "hooks= table states" doc-hooks-states doc-states

                  table_rows '| Code ' | sed -n 's/^| `\([0-9]*\)`.*/\1/p' >doc-codes
                  { sed -n 's/^PGH_[A-Z_]*=\([0-9][0-9]*\)$/\1/p' "$lib"; echo 1; } >code-codes
                  compare "exit codes" doc-codes code-codes

                  if [ "$rc" -ne 0 ]; then exit 1; fi
                  echo "OK: docs/hooks.md names match pg-hooks.sh and pg-hooks-lib.bash"
                  touch $out
                '';

            # Hermetic regression test for the run-unit-tests wrapper's
            # core.worktree tripwire (bead pg2-4c4nv). Runs the REAL wrapper in a
            # linked worktree of a throwaway repo against a fake `pg-test-runner`
            # and asserts: a clean run passes its exit code through; a runner that
            # writes core.worktree into the shared config makes the wrapper exit 12
            # (even when the runner itself passed); the wrapper never edits the
            # config; and the sandbox skip path is untouched.
            run-unit-tests-core-worktree-tripwire =
              let
                wrapper = import ./nix/run-unit-tests-wrapper.nix {
                  inherit pkgs;
                  configPath = "/nonexistent/pg-test-runner-config.json";
                };
              in
              pkgs.runCommand "check-run-unit-tests-core-worktree-tripwire"
                {
                  nativeBuildInputs = [
                    pkgs.git
                    pkgs.bash
                  ];
                }
                ''
                  set -euo pipefail
                  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
                  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
                  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
                  work="$TMPDIR/work"; mkdir -p "$work/main"
                  git -C "$work/main" init -q -b main
                  git -C "$work/main" commit -q --allow-empty -m init
                  git -C "$work/main" worktree add -q "$work/wt" -b feature
                  common="$work/main/.git"

                  fakebin="$TMPDIR/fakebin"; mkdir -p "$fakebin"
                  cat > "$fakebin/pg-test-runner" <<'FAKE'
                  #!/bin/sh
                  [ -n "$FAKE_LEAK" ] && git config --file "$FAKE_COMMON/config" core.worktree "$FAKE_LEAK"
                  exit "''${FAKE_RC:-0}"
                  FAKE
                  chmod +x "$fakebin/pg-test-runner"

                  # NIX_BUILD_TOP is set by the builder; the wrapper would skip. Unset
                  # it per-invocation except for the skip-path case.
                  run() { (cd "$work/wt" && env -u NIX_BUILD_TOP -u IN_NIX_BUILD PATH="$fakebin:$PATH" FAKE_COMMON="$common" "$@" ${wrapper} some/file) ; }

                  fail() { echo "FAIL: $*" >&2; exit 1; }

                  rc=0; run env FAKE_RC=0 || rc=$?
                  [ "$rc" -eq 0 ] || fail "clean run should exit 0, got $rc"

                  rc=0; run env FAKE_RC=3 || rc=$?
                  [ "$rc" -eq 3 ] || fail "runner failure (3) must pass through, got $rc"

                  rc=0; output="$(run env FAKE_RC=0 FAKE_LEAK="$work/wt" 2>&1)" || rc=$?
                  [ "$rc" -eq 12 ] || fail "leak must exit 12 even when runner passed, got $rc: $output"
                  echo "$output" | grep -q "TRIPWIRE: core.worktree" || fail "missing TRIPWIRE message: $output"
                  [ "$(git config --file "$common/config" --get core.worktree)" = "$work/wt" ] || fail "wrapper must not edit the config (report only)"

                  # Pre-existing core.worktree that does not change: warn, no trip.
                  rc=0; output="$(run env FAKE_RC=0 2>&1)" || rc=$?
                  [ "$rc" -eq 0 ] || fail "unchanged pre-existing value must not trip, got $rc: $output"
                  echo "$output" | grep -q "already sets core.worktree" || fail "missing pre-existing warning: $output"

                  # Sandbox skip path (NIX_BUILD_TOP present) still exits 0 without the runner.
                  rc=0; (cd "$work/wt" && PATH="$fakebin:$PATH" FAKE_RC=9 NIX_BUILD_TOP=/x ${wrapper}) >/dev/null || rc=$?
                  [ "$rc" -eq 0 ] || fail "sandbox skip should exit 0, got $rc"

                  echo "OK: core.worktree tripwire behaves as specified"
                  touch $out
                '';

            # bats test of the run-unit-tests wrapper's Go toolchain pinning: with a
            # fake older `go` earlier on PATH, the runner still sees the flake's
            # pinned pkgs.go first and GOTOOLCHAIN=local exported.
            run-unit-tests-pinned-go =
              let
                wrapper = import ./nix/run-unit-tests-wrapper.nix {
                  inherit pkgs;
                  configPath = "/nonexistent/pg-test-runner-config.json";
                };
              in
              pkgs.runCommand "check-run-unit-tests-pinned-go"
                {
                  nativeBuildInputs = [
                    pkgs.bats
                    pkgs.git
                  ];
                  WRAPPER = "${wrapper}";
                  PINNED_GO_BIN = "${pkgs.go}/bin";
                }
                ''
                  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
                  bats ${./nix/tests/test-run-unit-tests-pinned-go.bats}
                  touch $out
                '';

            # The repo golangci-lint config (used by the commit hook and mkGoLint)
            # caps the linter at 2 workers, and is still a valid v2 config.
            golangci-config-concurrency =
              pkgs.runCommand "check-golangci-config-concurrency"
                {
                  nativeBuildInputs = [
                    pkgs.golangci-lint
                    pkgs.yq-go
                  ];
                }
                ''
                  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
                  yq -e '.run.concurrency == 2' ${./.golangci.yml}
                  golangci-lint config verify --config ${./.golangci.yml}
                  touch $out
                '';

            # bats test of the opt-in golangci hook builder (nix/golangci-hook.nix)
            # against the real golangci-lint and go in a throwaway git repo.
            golangci-hook =
              let
                hook = (import ./nix/golangci-hook.nix { inherit pkgs; }).entry;
              in
              pkgs.runCommand "check-golangci-hook"
                {
                  nativeBuildInputs = [
                    pkgs.bats
                    pkgs.git
                  ];
                  HOOK = hook;
                }
                ''
                  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
                  bats ${./nix/tests/test-golangci-hook.bats}
                  touch $out
                '';

            # bats test of the opt-in pg-go-vet hook builder (nix/pg-go-vet-hook.nix)
            # against the real pg-go-vet and go in a throwaway git repo.
            pg-go-vet-hook =
              let
                hook = (import ./nix/pg-go-vet-hook.nix { inherit pkgs; }).entry;
              in
              pkgs.runCommand "check-pg-go-vet-hook"
                {
                  nativeBuildInputs = [
                    pkgs.bats
                    pkgs.git
                    pkgs.go
                  ];
                  HOOK = hook;
                  EXPECTED_GO = pkgs.go;
                }
                ''
                  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
                  bats ${./nix/tests/test-pg-go-vet-hook.bats}
                  touch $out
                '';

            # Pure-function unit tests for lib/ul-pin.nix:isUnpinnedUpdateLocks,
            # the predicate behind the auto-contributed update-locks-pinned guard
            # (bead pg2-o784p). Covers detected (bare), not-detected (pinned), and
            # not-detected (base direct-source) cases.
            update-locks-pin-predicate =
              let
                failures = pkgs.lib.runTests (import ./lib/ul-pin-tests.nix { inherit (pkgs) lib; });
              in
              pkgs.runCommand "check-update-locks-pin-predicate" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            # Unit tests for lib/launchd-background-band.nix (nix-personal ADR 0063):
            # pass cases, one negative control per rule id LB1-LB4, blank-decision
            # type rejection, and the every-rule-id-has-a-negative-case mutant control.
            launchd-background-band-tests =
              let
                failures = import ./lib/launchd-background-band-tests.nix { inherit (pkgs) lib; };
              in
              pkgs.runCommand "check-launchd-background-band-tests" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            # Fixture test for the NRB_REV extraction jq filter that each consumer
            # update-locks.sh uses to pin the resolver (bead pg2-o784p). Asserts both
            # branches: node present -> rev; node absent -> empty (unpinned fallback).
            update-locks-nrb-rev-filter =
              pkgs.runCommand "check-update-locks-nrb-rev-filter" { nativeBuildInputs = [ pkgs.jq ]; }
                ''
                  set -euo pipefail
                  filter='.locks.nodes."phillipgreenii-nix-base".locked.rev // empty'
                  got=$(echo '{"locks":{"nodes":{"phillipgreenii-nix-base":{"locked":{"rev":"deadbeef"}}}}}' | jq -r "$filter")
                  [ "$got" = "deadbeef" ] || { echo "expected deadbeef, got '$got'" >&2; exit 1; }
                  got=$(echo '{"locks":{"nodes":{"other":{}}}}' | jq -r "$filter")
                  [ -z "$got" ] || { echo "expected empty, got '$got'" >&2; exit 1; }
                  touch $out
                '';

            # Pure-function unit tests for lib/version.nix:mkVersion.
            version-lib =
              let
                failures = pkgs.lib.runTests (import ./lib/version-tests.nix);
              in
              pkgs.runCommand "check-version-lib" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            # Pure-function unit tests for lib/claude-marketplace.nix.
            claude-marketplace-lib =
              let
                failures = pkgs.lib.runTests (import ./lib/claude-marketplace-tests.nix { inherit pkgs; });
              in
              pkgs.runCommand "check-claude-marketplace-lib" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            # Builds a fixture with executable scripts through all three marketplace
            # builders and asserts the bash scripts get a store-bash shebang (so each
            # run skips the /usr/bin/env hop), a non-bash shebang is untouched, exec
            # bits survive, and plugin.json / version stamps are unaffected. A plain
            # `cp -r` of the fixture is the negative control (keeps the env shebangs).
            claude-marketplace-shebang =
              let
                builders = mkClaudeMarketplaceBuilders { inherit pkgs lib; };
                fixtureRoot = ./lib/tests/claude-marketplace-shebang-fixture;
                pluginSrc = fixtureRoot + "/shebang-plug";
                plugin = builders.mkClaudePlugin { src = pluginSrc; };
                marketplace = builders.mkClaudeMarketplace { src = fixtureRoot; };
                routerPlugin = builders.mkClaudeHookRouterPlugin {
                  name = "shebang-router";
                  declared = "0.0.0";
                  sources = [
                    {
                      name = "shebang-plug";
                      src = pluginSrc;
                      includeSkills = true;
                    }
                  ];
                };
                marketplacePlugin = builtins.head marketplace.plugins;
              in
              pkgs.runCommand "check-claude-marketplace-shebang" { nativeBuildInputs = [ pkgs.jq ]; } ''
                fail() { echo "FAIL: $*" >&2; exit 1; }

                # assert_rewritten <dir>: run.sh -> store bash, tool.py untouched, both +x
                assert_rewritten() {
                  d="$1"; label="$2"
                  first=$(head -n1 "$d/run.sh")
                  case "$first" in
                    "#!/nix/store/"*/bin/bash) ;;
                    *) fail "$label: run.sh shebang not store bash: $first" ;;
                  esac
                  [ "$(head -n1 "$d/tool.py")" = "#!/usr/bin/env python3" ] \
                    || fail "$label: tool.py shebang changed: $(head -n1 "$d/tool.py")"
                  [ -x "$d/run.sh" ] || fail "$label: run.sh lost its exec bit"
                  [ -x "$d/tool.py" ] || fail "$label: tool.py lost its exec bit"
                  echo "ok: $label"
                }

                # Negative control: an unpatched copy keeps env shebangs, so the
                # assertions above cannot pass vacuously.
                mkdir control
                cp -r ${pluginSrc}/. control/
                [ "$(head -n1 control/scripts/run.sh)" = "#!/usr/bin/env bash" ] \
                  || fail "negative control: plain copy did not keep env bash shebang"
                [ "$(head -n1 control/scripts/tool.py)" = "#!/usr/bin/env python3" ] \
                  || fail "negative control: plain copy changed tool.py shebang"
                if ( assert_rewritten control/scripts control ) 2>/dev/null; then
                  fail "negative control: assert_rewritten accepted an unpatched copy"
                fi

                assert_rewritten ${plugin}/scripts mkClaudePlugin-scripts
                assert_rewritten ${plugin}/skills/demo/scripts mkClaudePlugin-skill-scripts
                assert_rewritten ${marketplace}/shebang-plug/scripts mkClaudeMarketplace-scripts
                assert_rewritten ${marketplace}/shebang-plug/skills/demo/scripts mkClaudeMarketplace-skill-scripts
                assert_rewritten ${routerPlugin}/skills/shebang-plug/demo/scripts mkClaudeHookRouterPlugin-skill-scripts

                # plugin.json is byte-identical to the version-stamped source manifest.
                check_manifest() {
                  jq --arg v ${pkgs.lib.escapeShellArg marketplacePlugin.version} '.version = $v | del(.requires, .uses)' \
                    ${pluginSrc}/.claude-plugin/plugin.json > expected.json
                  cmp expected.json "$1" || fail "$2: plugin.json differs from stamped source"
                }
                check_manifest ${plugin}/.claude-plugin/plugin.json mkClaudePlugin
                check_manifest ${marketplace}/shebang-plug/.claude-plugin/plugin.json mkClaudeMarketplace

                # Version stamps: content-based and identical across builders.
                [ ${pkgs.lib.escapeShellArg plugin.version} = ${pkgs.lib.escapeShellArg marketplacePlugin.version} ] \
                  || fail "plugin and marketplace stamps disagree"
                case ${pkgs.lib.escapeShellArg plugin.version} in
                  1.0.0+*) ;;
                  *) fail "unexpected stamp form" ;;
                esac

                touch $out
              '';

            # Built manifests must not carry the feature-id `requires`/`uses` keys
            # (Claude Code's `plugin validate` warns on them as unknown fields), while
            # the source manifests keep them and the passthru still exports them.
            claude-marketplace-manifest-keys =
              let
                builders = mkClaudeMarketplaceBuilders { inherit pkgs lib; };
                fixtureRoot = ./lib/tests/claude-marketplace-fixture;
                plugin = builders.mkClaudePlugin { src = fixtureRoot + "/plug-b"; };
                marketplace = builders.mkClaudeMarketplace { src = fixtureRoot; };
                passthruB = builtins.head (builtins.filter (p: p.name == "plug-b") marketplace.plugins);
              in
              pkgs.runCommand "check-claude-marketplace-manifest-keys" { nativeBuildInputs = [ pkgs.jq ]; } ''
                fail() { echo "FAIL: $*" >&2; exit 1; }
                has() { jq -e "has(\"$2\")" "$1" >/dev/null; }

                # Negative control: the source manifest has both keys.
                for k in requires uses; do
                  has ${fixtureRoot}/plug-b/.claude-plugin/plugin.json $k \
                    || fail "source manifest lost $k (control invalid)"
                done

                for m in ${plugin}/.claude-plugin/plugin.json ${marketplace}/plug-b/.claude-plugin/plugin.json; do
                  for k in requires uses; do
                    if has "$m" $k; then fail "$m still has $k"; fi
                  done
                  jq -e '.name == "plug-b" and (.version | contains("+"))' "$m" >/dev/null \
                    || fail "$m: other fields/version stamp damaged"
                done

                # passthru still carries the feature ids.
                [ ${pkgs.lib.escapeShellArg (builtins.toJSON plugin.requires)} = '["feat-x","feat-y"]' ] || fail "plugin passthru requires"
                [ ${pkgs.lib.escapeShellArg (builtins.toJSON plugin.uses)} = '["feat-z"]' ] || fail "plugin passthru uses"
                [ ${pkgs.lib.escapeShellArg (builtins.toJSON passthruB.requires)} = '["feat-x","feat-y"]' ] || fail "marketplace passthru requires"
                [ ${pkgs.lib.escapeShellArg (builtins.toJSON passthruB.uses)} = '["feat-z"]' ] || fail "marketplace passthru uses"

                touch $out
              '';

            # A2 (ADR 0071, bead tc-rjzd3.3): pure-eval unit tests for
            # mkClaudeHookRouterPlugin (lib/claude-marketplace.nix), covering what is
            # provable without realizing a derivation -- see
            # lib/claude-hook-router-tests.nix's own header for what this suite can and
            # cannot assert (and why A3, above/below, exists to cover the rest).
            claude-hook-router-lib =
              let
                failures = pkgs.lib.runTests (import ./lib/claude-hook-router-tests.nix { inherit pkgs; });
              in
              pkgs.runCommand "check-claude-hook-router-lib" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            # Per-clone hook bundle (bead pg2-pla9d.7): eval tests for the
            # fixers / stampPaths / bundle.enable options and the pg-hooks-bundle
            # output of flake-modules/pre-commit.nix. Pure evaluation; the real
            # bundle's layout is built and inspected by pg-hooks-bundle-layout.
            pg-hooks-bundle-tests =
              let
                failures = pkgs.lib.runTests (
                  import ./lib/pg-hooks-bundle-tests.nix { inherit pkgs inputs system; }
                );
              in
              pkgs.runCommand "check-pg-hooks-bundle-tests" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            # Builds the real bundle (exposed pre-cutover as
            # legacyPackages.<system>.pgHooksBundle) and asserts its layout: the
            # files spec 4.2 lists, executable bin/, plain-JSON config, and that
            # stages.json has the `{ stage: [ { id, reason } ] }` shape the
            # pg-hooks CLI reads (modules/pg-hooks/pg-hooks/pg-hooks.sh).
            pg-hooks-bundle-layout =
              pkgs.runCommand "check-pg-hooks-bundle-layout" { nativeBuildInputs = [ pkgs.jq ]; }
                ''
                  b=${self.legacyPackages.${system}.pgHooksBundle}
                  test -x "$b/bin/prek"
                  test -x "$b/bin/pg-hooks-run"
                  test -f "$b/lib/pg-hooks-lib.bash"
                  for f in prek-config.json stages.json fixers.json hook-kinds.json meta.json; do
                    test -s "$b/$f" || { echo "missing or empty: $f" >&2; exit 1; }
                  done
                  jq -e '.repos | length > 0' "$b/prek-config.json" >/dev/null
                  jq -e 'type == "object" and ([.[][]] | all(has("id") and has("reason")))' "$b/stages.json" >/dev/null
                  jq -e 'has("pre-commit")' "$b/stages.json" >/dev/null
                  jq -e 'type == "array" and (map(.name) | index("statix")) != null and all(has("command") and has("mode"))' "$b/fixers.json" >/dev/null
                  jq -e '.stampPaths == [] or (.stampPaths | type == "array")' "$b/meta.json" >/dev/null
                  jq -e '(.stampInputs | type) == "array" and all(.stampInputs[]; type == "string" and length > 0)' "$b/meta.json" >/dev/null
                  jq -e '.stages == (input | keys)' "$b/meta.json" "$b/stages.json" >/dev/null
                  touch $out
                '';

            # `pg-hooks fix` against the REAL bundle's fixers (bead pg2-pla9d.9):
            # the bats suite uses stand-in fixers, so this is the one place the
            # shipped treefmt / statix / trailing-whitespace / end-of-file-fixer
            # commands run end to end. A fixture repo with an unformatted .nix,
            # .md and .txt file is staged, fixed, and fixed again: the first run
            # MUST change every file (the check is not vacuous) and restage them
            # with no unstaged remainder; the second run MUST be a no-op.
            pg-hooks-fix-real-tools =
              pkgs.runCommand "check-pg-hooks-fix-real-tools"
                {
                  nativeBuildInputs = [
                    pkgs.git
                    pkgs.jq
                  ];
                }
                ''
                  bundle=${self.legacyPackages.${system}.pgHooksBundle}
                  pgh=${pgHooksScripts.pg-hooks.script}/bin/pg-hooks
                  export HOME="$TMPDIR/home" GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null
                  mkdir -p "$HOME"

                  repo="$TMPDIR/repo"
                  mkdir -p "$repo"
                  cd "$repo"
                  git init -q -b main
                  git config user.email check@bashfixture.invalid
                  git config user.name "pg-hooks-fix-real-tools"
                  git config core.hooksPath /dev/null
                  # treefmt's project root marker (projectRootFile = "flake.nix").
                  printf '{ }\n' >flake.nix
                  git add flake.nix
                  git commit -q -m root

                  # Install the real bundle the way the installer lays it out.
                  mkdir -p .git/pg-hooks/gen-1
                  ln -s "$bundle" .git/pg-hooks/gen-1/bundle
                  printf 'gen-1\n' >.git/pg-hooks/current

                  printf '{a=1;b   =  2;}\n' >bad.nix
                  printf 'let x = 1; in { x = x; }\n' >lint.nix
                  printf '#   Title\n\n*   item one\n*   item two\n\n|a|b|\n|-|-|\n|1|2|\n' >bad.md
                  printf 'hello   \nworld' >bad.txt
                  cp bad.nix bad.nix.orig
                  cp lint.nix lint.nix.orig
                  cp bad.md bad.md.orig
                  cp bad.txt bad.txt.orig
                  git add bad.nix lint.nix bad.md bad.txt

                  "$pgh" fix || { echo "FAIL: first pg-hooks fix exited $?" >&2; exit 1; }

                  for f in bad.nix lint.nix bad.md bad.txt; do
                    if [ "$(git show ":$f" | git hash-object --stdin)" = "$(git hash-object "$f.orig")" ]; then
                      echo "FAIL: $f was not changed by pg-hooks fix (vacuous check)" >&2
                      exit 1
                    fi
                  done
                  if ! git diff --quiet -- bad.nix lint.nix bad.md bad.txt; then
                    echo "FAIL: pg-hooks fix left unstaged changes (it must restage)" >&2
                    git diff --no-ext-diff --stat >&2
                    exit 1
                  fi
                  if git show :lint.nix | grep -q 'x = x'; then
                    echo "FAIL: statix did not fix lint.nix" >&2
                    exit 1
                  fi
                  if git show :bad.txt | grep -q ' $'; then
                    echo "FAIL: trailing whitespace remains in bad.txt" >&2
                    exit 1
                  fi
                  if [ -n "$(git show :bad.txt | tail -c 1)" ]; then
                    echo "FAIL: bad.txt does not end in a newline" >&2
                    exit 1
                  fi

                  before=$(git ls-files -s)
                  "$pgh" fix || { echo "FAIL: second pg-hooks fix exited $?" >&2; exit 1; }
                  if [ "$(git ls-files -s)" != "$before" ]; then
                    echo "FAIL: second pg-hooks fix changed the index (not idempotent)" >&2
                    exit 1
                  fi
                  if ! git diff --quiet -- bad.nix lint.nix bad.md bad.txt; then
                    echo "FAIL: second pg-hooks fix left unstaged changes" >&2
                    exit 1
                  fi
                  touch $out
                '';

            # The check-grafana-alert-uids hook against the REAL bundle (bead
            # pg2-hlxmkk): the bats suite proves the script's verdicts; this proves
            # the bundle WIRING -- that prek selects the right files (`grafana/
            # alerting/*.yaml`, not rule-tests/ fixtures, not other directories) and
            # runs the real script and yq-go from the bundle. A 41-character rule
            # uid, a duplicate rule uid and a 41-character receiver uid MUST each
            # exit 10; a 40-character uid, a rule-test fixture and an alerting file
            # outside grafana/ MUST exit 0.
            pg-hooks-grafana-alert-uids-real-tools =
              pkgs.runCommand "check-pg-hooks-grafana-alert-uids-real-tools"
                {
                  nativeBuildInputs = [ pkgs.git ];
                }
                ''
                  bundle=${self.legacyPackages.${system}.pgHooksBundle}
                  pgh=${pgHooksScripts.pg-hooks.script}/bin/pg-hooks
                  export HOME="$TMPDIR/home" GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null
                  mkdir -p "$HOME"

                  repo="$TMPDIR/repo"
                  mkdir -p "$repo"
                  cd "$repo"
                  git init -q -b main
                  git config user.email check@bashfixture.invalid
                  git config user.name "pg-hooks-grafana-alert-uids-real-tools"
                  git config core.hooksPath /dev/null
                  mkdir -p .git/pg-hooks/gen-1
                  ln -s "$bundle" .git/pg-hooks/gen-1/bundle
                  printf 'gen-1\n' >.git/pg-hooks/current

                  uid40=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                  uid41=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
                  [ "''${#uid40}" -eq 40 ] && [ "''${#uid41}" -eq 41 ]

                  mkdir -p pkg/grafana/alerting/rule-tests other/alerting
                  rules() {
                    printf 'apiVersion: 1\ngroups:\n  - orgId: 1\n    name: g\n    rules:\n'
                    for u in "$@"; do printf '      - uid: %s\n' "$u"; done
                  }
                  printf 'apiVersion: 1\ngroups:\n  - orgId: 1\n    name: g\n    folder: Sixth Folder\n    rules:\n      - uid: r1\n' >pkg/grafana/alerting/badfolder.yaml
                  printf 'apiVersion: 1\ngroups:\n  - orgId: 1\n    name: g\n    folder: Build & Nix\n    rules:\n      - uid: r1\n' >pkg/grafana/alerting/okfolder.yaml
                  rules "$uid40" >pkg/grafana/alerting/ok40.yaml
                  rules "$uid41" >pkg/grafana/alerting/long41.yaml
                  rules dup dup >pkg/grafana/alerting/dup.yml
                  printf 'apiVersion: 1\ncontactPoints:\n  - name: cp\n    receivers:\n      - uid: %s\n' "$uid41" >pkg/grafana/alerting/receiver41.yaml
                  rules "$uid41" >pkg/grafana/alerting/rule-tests/fixture.test.yaml
                  rules "$uid41" >other/alerting/outside.yaml
                  git add -A
                  git commit -q -m fixtures

                  hook() { "$pgh" run pre-commit "$@" -- check-grafana-alert-uids; }
                  expect() {
                    want=$1 file=$2 pattern=$3
                    rc=0
                    hook_out="$(hook "$file" 2>&1)" || rc=$?
                    if [ "$rc" -ne "$want" ]; then
                      echo "FAIL: $file: expected exit $want, got $rc" >&2
                      echo "$hook_out" >&2
                      exit 1
                    fi
                    if [ -n "$pattern" ] && ! printf '%s' "$hook_out" | grep -q -- "$pattern"; then
                      echo "FAIL: $file: output lacks '$pattern'" >&2
                      echo "$hook_out" >&2
                      exit 1
                    fi
                  }

                  expect 0 pkg/grafana/alerting/ok40.yaml ""
                  expect 0 pkg/grafana/alerting/okfolder.yaml ""
                  expect 10 pkg/grafana/alerting/badfolder.yaml "folder 'Sixth Folder' is not an allowed"
                  expect 10 pkg/grafana/alerting/long41.yaml "$uid41"
                  expect 10 pkg/grafana/alerting/dup.yml "more than once"
                  expect 10 pkg/grafana/alerting/receiver41.yaml "contact-point receiver uid"
                  expect 0 pkg/grafana/alerting/rule-tests/fixture.test.yaml ""
                  expect 0 other/alerting/outside.yaml ""
                  touch $out
                '';

            # A3 (ADR 0071, bead tc-rjzd3.4): builds a mkClaudeHookRouterPlugin-generated
            # fixture plugin and runs `claude plugin validate ./result` against it — the one
            # Tier-3 (docs/claude-marketplaces.md) validation step confirmed local/no-network
            # (correctness review, against plugins-reference.md: validate checks manifest
            # schema only), so it belongs in a nix check rather than staying a manual
            # build-inspection step. This is the builder family's own most dangerous failure
            # mode — the symlink-drop behavior Claude Code's directory-source cache-copy
            # silently triggers on, which a pure-eval nix test (A2) cannot catch.
            #
            # Also asserts the check itself is not vacuous (mirrors the
            # shellcheck-allowwarnings-errors-not-swallowed idiom above): `claude plugin
            # validate` is run against BOTH a valid fixture (must pass) and a deliberately
            # malformed directory with no `.claude-plugin/plugin.json` (must fail).
            #
            # Preflight (ADR 0071 A3's "one preflight concern the confirmation doesn't
            # cover"): whether the `claude` binary's own process startup (telemetry, an
            # update check) stays silent/network-less regardless of `plugin validate` itself.
            # Confirmed empirically (2026-09-19): `claude plugin validate` completes with no
            # network access needed with these env vars set; they are set explicitly below
            # rather than assumed silent.
            #
            # `pkgs.claude-code` (nixpkgs) is unfree; this repo's own `pkgs` does not set
            # `config.allowUnfree` (and MUST NOT, repo-wide, for one check's sake), so a
            # separate, scoped nixpkgs instantiation supplies just this derivation's `claude`.
            claude-hook-router-plugin-validate =
              let
                claudeUnfreePkgs = import inputs.nixpkgs {
                  inherit system;
                  config.allowUnfree = true;
                };
                fixturePlugin = (mkClaudeMarketplaceBuilders { inherit pkgs lib; }).mkClaudeHookRouterPlugin {
                  name = "check-hook-router-fixture";
                  declared = "0.0.0";
                  sources = [
                    {
                      name = "plug-a";
                      src = ./lib/tests/claude-marketplace-fixture/plug-a;
                    }
                  ];
                };
                malformedPlugin = pkgs.runCommand "malformed-plugin-fixture" { } ''
                  mkdir -p "$out"
                '';
              in
              pkgs.runCommand "check-claude-hook-router-plugin-validate"
                {
                  nativeBuildInputs = [ claudeUnfreePkgs.claude-code ];
                }
                ''
                  export HOME="$TMPDIR"
                  export DISABLE_TELEMETRY=1
                  export DISABLE_ERROR_REPORTING=1
                  export DISABLE_AUTOUPDATER=1
                  export DISABLE_NON_ESSENTIAL_MODEL_CALLS=1

                  echo "validating a VALID mkClaudeHookRouterPlugin-generated fixture (must pass)..."
                  if ! claude plugin validate ${fixturePlugin}; then
                    echo "FAIL: claude plugin validate rejected a valid mkClaudeHookRouterPlugin-generated fixture plugin" >&2
                    exit 1
                  fi

                  echo "validating a MALFORMED plugin directory (must fail, proving the check isn't vacuous)..."
                  if claude plugin validate ${malformedPlugin}; then
                    echo "FAIL: claude plugin validate PASSED a directory with no .claude-plugin manifest -- the check is vacuous" >&2
                    exit 1
                  fi

                  touch "$out"
                '';

            # Regression guard for the pnwf runner agents' turn-boundary contract
            # (bead pg2-es5nn). `pnwf-update-runner` once started the long
            # `pnwf update-relock --set` step with `run_in_background` and then
            # ENDED ITS TURN "waiting for the notification" — but only the MAIN
            # session survives to receive one, so the job was torn down mid-relock:
            # no strict-JSON status line, and a half-relocked set whose own
            # cleanliness pre-flight then REFUSED the re-run. Both runner
            # definitions therefore carry the "One Turn, Foreground Only" rule
            # (R1-R4) and the `600000` ms foreground ceiling. Since bead
            # pg2-fy8wq the relock is no longer a runner stage at all: it runs
            # in the MAIN session as a background job, so `pnwf-update-runner`'s
            # R4 is the prohibition on running it, and the incomplete-update
            # halt reason lives in the /pn-workspace-update command, while
            # `pnwf-runner` (sync) keeps its incomplete-sync halt reason.
            # Since bead pg2-td9zo the validate build is not a runner stage of
            # the update flow either: a runner-owned `pn workspace build` that hit
            # the ceiling halted `validate-failed` while the harness left the
            # build running as an ORPHAN with no readable exit status, and the
            # documented recovery would have started a second build beside it.
            # `pnwf-update-runner` is fork-only (its R5 forbids the build), and
            # /pn-workspace-update runs the build itself as a background job
            # through the `validate-workforest` skill, whose step 3 carries the
            # rule. `pnwf-runner` (sync) still builds in Stage 3 and records why
            # (R2), so it is deliberately NOT asserted here.
            # Nothing else validates these markdown definitions
            # (treefmt only formats them), so assert the load-bearing text is
            # present AND that no path re-permits backgrounding: every
            # `run_in_background` mention MUST sit on a prohibition line.
            pnwf-runner-turn-boundary-rule = pkgs.runCommand "check-pnwf-runner-turn-boundary-rule" { } ''
              set -euo pipefail
              update_runner=${./pn-workspace-rules/agents/pnwf-update-runner.md}
              sync_runner=${./pn-workspace-rules/agents/pnwf-runner.md}
              update_cmd=${./pn-workspace-rules/commands/pn-workspace-update.md}
              sync_cmd=${./pn-workspace-rules/commands/pn-workspace-sync.md}
              validate_skill=${./pn-workspace-rules/skills/validate-workforest/SKILL.md}

              for f in "$update_runner" "$sync_runner"; do
                for needle in \
                  'Constraint: One Turn, Foreground Only' \
                  '**R1**' '**R2**' '**R3**' '**R4**' \
                  '600000'; do
                  grep -qF -- "$needle" "$f" || {
                    echo "$f: missing required text: $needle" >&2
                    exit 1
                  }
                done

                # Every run_in_background mention in a RUNNER must be a
                # prohibition. Judged over a 3-line window (the mention plus the
                # two lines above it) so a reflow cannot fail this spuriously
                # while a genuinely permissive sentence still trips it.
                awk -v file="$f" '
                  /run_in_background/ {
                    if ((prev2 " " prev1 " " $0) !~ /MUST NOT/) {
                      printf "%s:%d: %s\n", file, FNR, $0 > "/dev/stderr"
                      bad = 1
                    }
                  }
                  { prev2 = prev1; prev1 = $0 }
                  END { exit bad ? 1 : 0 }
                ' "$f" || {
                  echo "$f: run_in_background named outside a MUST NOT prohibition (see above) — a subagent cannot await its own background job across the end of its turn" >&2
                  exit 1
                }
              done

              # The update runner must keep refusing the relock (bd pg2-fy8wq)...
              grep -qF -- 'You MUST NOT run the relock' "$update_runner" || {
                echo "pnwf-update-runner.md: missing the R4 prohibition on running the relock" >&2
                exit 1
              }
              # ...and the command, which now owns that step in the main session,
              # must carry the halt reason and run the relock as a background job.
              grep -qF -- 'incomplete-update' "$update_cmd" || {
                echo "pn-workspace-update.md: missing the incomplete-update halt reason" >&2
                exit 1
              }
              grep -qF -- 'pnwf update-relock --set' "$update_cmd" || {
                echo "pn-workspace-update.md: missing the main-session relock step" >&2
                exit 1
              }
              grep -qF -- 'run_in_background: true' "$update_cmd" || {
                echo "pn-workspace-update.md: the relock step no longer runs as a background job" >&2
                exit 1
              }
              # The scope default (flake) is delivered by this argument hint, so
              # it needs an automated guard.
              grep -qF -- 'argument-hint: "[siblings|flake|full]"' "$update_cmd" || {
                echo "pn-workspace-update.md: missing the scope argument-hint" >&2
                exit 1
              }
              grep -qF -- 'incomplete-sync' "$sync_runner" || {
                echo "pnwf-runner.md: missing the incomplete-sync halt reason" >&2
                exit 1
              }

              # bd pg2-td9zo: the validate build left the update runner too. The
              # runner must refuse it (R5)...
              grep -qF -- 'You MUST NOT run `pn workspace build`' "$update_runner" || {
                echo "pnwf-update-runner.md: missing the R5 prohibition on running the validate build" >&2
                exit 1
              }
              # ...the command must no longer dispatch a validate runner...
              if grep -qF -- 'STAGE = validate' "$update_cmd"; then
                echo "pn-workspace-update.md: names a STAGE = validate runner dispatch again; the validate build belongs in the main session as a background job (bd pg2-td9zo)" >&2
                exit 1
              fi
              # ...and must run BOTH long steps (the relock and the validate build)
              # as background jobs in the main session.
              grep -qF -- 'pn workspace build' "$update_cmd" || {
                echo "pn-workspace-update.md: missing the main-session validate build" >&2
                exit 1
              }
              bg_jobs=$(grep -cF -- 'run_in_background: true' "$update_cmd" || true)
              [ "$bg_jobs" -ge 2 ] || {
                echo "pn-workspace-update.md: expected the relock AND the validate build to run as background jobs (found $bg_jobs run_in_background: true lines)" >&2
                exit 1
              }
              # The skill the command invokes must carry the rule for a validating
              # session that can await a notification.
              grep -qF -- 'MUST run the build as a background job' "$validate_skill" || {
                echo "validate-workforest/SKILL.md: missing the rule that the main session runs the build as a background job" >&2
                exit 1
              }

              # The dispatch brief is a named contributing factor: each command
              # must WITHHOLD the background option from its runner.
              for f in "$update_cmd" "$sync_cmd"; do
                grep -qF -- 'MUST NOT offer the runner `run_in_background`' "$f" || {
                  echo "$f: dispatch step no longer withholds run_in_background from the runner" >&2
                  exit 1
                }
              done

              touch $out
            '';

            # Regression guard for the audit-worktrees skill after it was rebuilt
            # around wtaudit (the tested scan/remove command). The skill is prose, so
            # nothing else validates it (treefmt only formats it): assert the load-
            # bearing wording of the scan and remove steps, the never-second-guess-
            # keep rule, the stop rules, the exit-code handling table, the reclaim
            # note, the update-ref -d compare-and-swap carve-out in the Safety
            # contract and the removal-route audit rows. The old claim guard (a freshly
            # isolated drain worktree is vacuously an ancestor of the primary while its
            # bead is claimed) now lives in the tool and its bats tests; the skill must
            # not grow a hand-run probe back, so the negative needles below fail on
            # the old instructions.
            audit-worktrees-drain-claim-guard = pkgs.runCommand "check-audit-worktrees-drain-claim-guard" { } ''
              set -euo pipefail
              f=${./pn-workspace-rules/skills/audit-worktrees/SKILL.md}

              for needle in \
                '## Step 1 — Scan (read-only)' \
                'Run `wtaudit scan > <fresh scratch file>`' \
                "jq -e '.schema_version == 1'" \
                'a schema mismatch' \
                'MUST NEVER second-guess a `keep` row' \
                'do not remove, relabel or otherwise act on it' \
                'MUST NOT re-derive its facts by hand' \
                'MUST stop and report, without falling back to manual removal' \
                'when `wtaudit scan` exits 2 or 3' \
                'The `action` field is a closed enum (`keep`, `remove`, `reclaim`, `agent`)' \
                '**2a. `keep` — report, never act.**' \
                '**2b. `remove` and `reclaim` — dispatch `wtaudit remove`.**' \
                'wtaudit remove --repo <repo_path> --branch <branch> --expect-tip <tip>' \
                'and none of them is ever retried' \
                '| 0    | the worktree (if any) and the branch are gone' \
                '| 10   | refused before acting' \
                '| 11   | the worktree is gone but the branch remains' \
                '| 12   | the candidate is a set member' \
                '| 13   | the tool' \
                '| 2    | usage error' \
                '**Reclaim note.**' \
                'only then, the orchestrator MUST add one note' \
                'choose "was' \
                'removed with it, as it held nothing" when `removed_branch` is true' \
                'MUST NOT write the note when nothing was removed' \
                'audit-worktrees clean-up pass ran on <date>.' \
                "MUST NOT change the bead's status, assignee or labels" \
                '**2c. Sets — use the `sets[]` entry; sets go through `pnwf cleanup`.**' \
                '`remove-via-pnwf`' \
                'report the set only as "isolated, not yet worked"' \
                'MUST NOT research, land or reclaim it' \
                '**2d. `agent` — research and classify (Step 3).**' \
                'is NEVER removed by this skill' \
                '`bead-match-weak`' \
                're-run `wtaudit scan --repo <repo_path>`' \
                'MUST NEVER pass' \
                '`--force-dirty-worktree-removal`' \
                'compare-and-swap `git update-ref -d refs/heads/<branch> <expected-tip-sha>`' \
                'and never a bare `-D`' \
                'never runs `update-ref -d` itself' \
                'if a branch/worktree is patch-equivalent to main and the' \
                'Already `worktree-review`-labeled' \
                'MUST serialize action-subagent dispatches' \
                'MUST NOT use `subagent_type: "fork"`' \
                '**3d. Removal route audit (the complete list).**' \
                '| `remove` row (landed ancestor or patch-equivalent) → `wtaudit remove`' \
                '| `reclaim` row (zero commits, unclaimed bead) → `wtaudit remove`' \
                '| set, `remove-via-pnwf` → `pnwf cleanup <set>`' \
                '| `agent` abandoned, standalone → `wtaudit remove --keep-branch`' \
                '--expect-tip <tip> --keep-branch`' \
                'worktree removed, branch `<name>` kept' \
                'MUST NOT delete the branch by any means' \
                '| `agent` abandoned, set → report only' \
                '| `agent` vouched → `integrate-branch`' \
                'no removal or `integrate-branch` dispatch exists on these routes' \
                'A dirty worktree is reported `keep`' \
                '| remove or reclaim a `remove`/`reclaim` row' \
                'K -->|keep| KP' ; do
                grep -qF -- "$needle" "$f" || {
                  echo "$f: missing required text: $needle" >&2
                  exit 1
                }
              done

              # The old hand-run probes MUST NOT come back as agent instructions.
              for banned in \
                'A future `wtaudit` mode could reclaim' \
                'until it exists, a person or that mode' \
                'lsof -a' \
                'wtdone <branch>' \
                'git cherry <primary>' \
                'merge-base --is-ancestor' \
                'rev-list --count' \
                'Drain-claim guard (3a)' \
                'git worktree list --porcelain' \
                'status --porcelain'; do
                if grep -qF -- "$banned" "$f"; then
                  echo "$f: hand-run probe is back in the skill: $banned" >&2
                  exit 1
                fi
              done

              # Removal edges must go through the tool's two routes only, never
              # straight from a scan row to a hand-run remover.
              if grep -qE -- 'K -->\|(keep|agent)\| *(RM|RC)' "$f"; then
                echo "$f: a keep or agent row is wired to a wtaudit remove node" >&2
                exit 1
              fi

              touch $out
            '';

            # Regression guard for the dropped full-flake-check land gate (bead
            # pg2-pla9d.1; operator ruling 2026-10-01). The ff-merge-to-main land
            # step that ran a full nix flake check was removed, and so was every
            # duplicate "run a full nix flake check before landing/committing"
            # mandate. This greps the agent-facing MARKDOWN fileset (CLAUDE.md
            # and pn-workspace-rules/**/*.md, minus docs/superpowers/** and
            # docs/adr/** — dated/point-in-time records) so a mandate cannot creep
            # back. flake.nix is deliberately NOT scanned: the patterns below
            # would self-match. Allowed phrasing: a line that also carries one of
            # the `allowed` phrases (the canonical ruling sentence) is exempt.
            # A synthetic bad fixture is scanned first so the check cannot pass
            # vacuously, and the Completion Gate MUST still state the ruling and
            # FF-1b's skip-with-one-notice behaviour.
            land-gate-rule-docs =
              let
                docs = lib.fileset.toSource {
                  root = ./.;
                  fileset = lib.fileset.unions [
                    ./CLAUDE.md
                    (lib.fileset.fileFilter (file: file.hasExt "md") ./pn-workspace-rules)
                  ];
                };
              in
              pkgs.runCommand "check-land-gate-rule-docs" { } ''
                set -euo pipefail
                forbidden=(
                  'FF-2a'
                  'flake-check-failed'
                  '[Tt]ier 1 completion gate'
                  'nix flake check`?\)? (MUST|must|should|SHOULD) (pass|run|succeed)'
                  'nix flake check`? (before|prior to|at) (land|commit|merg)'
                  '(MUST|must|SHOULD|should|[Aa]lways) (run|pass)[^.|]*nix flake check[^.|]*(before|at) (land|commit|merg)'
                )
                allowed=(
                  'is NOT a per-change or land-time gate'
                  'is NOT a land-time gate'
                )

                # scan FILE...: print every forbidden, non-allowlisted line; exit 1 if any.
                scan() {
                  local bad=0 pat hits
                  for pat in "''${forbidden[@]}"; do
                    hits="$(grep -nHE -- "$pat" "$@" || true)"
                    for a in "''${allowed[@]}"; do
                      hits="$(printf '%s\n' "$hits" | grep -vF -- "$a" || true)"
                    done
                    if [ -n "$hits" ]; then
                      printf '%s\n' "$hits" >&2
                      bad=1
                    fi
                  done
                  return "$bad"
                }

                printf '%s\n' 'Test with `nix flake check` before committing.' >bad.md
                if scan bad.md 2>/dev/null; then
                  echo "FAIL: scan passed a known-bad fixture — the check is vacuous" >&2
                  exit 1
                fi

                mapfile -t files < <(find ${docs} -type f -name '*.md' \
                  -not -path '*/docs/superpowers/*' -not -path '*/docs/adr/*' | sort)
                [ "''${#files[@]}" -gt 1 ] || { echo "FAIL: no markdown files found to scan" >&2; exit 1; }
                if ! scan "''${files[@]}"; then
                  echo "FAIL: the lines above name the dropped land gate or mandate a full nix flake check at land/before committing (bead pg2-pla9d.1). Reword, e.g. 'a full nix flake check is NOT a land-time gate'." >&2
                  exit 1
                fi

                gate=${docs}/pn-workspace-rules/skills/pn-workspace-rules/SKILL.md
                for needle in \
                  'A full `nix flake check` is NOT a per-change or land-time gate' \
                  'FF-1b skips the hooks, relaying its one notice line'; do
                  grep -qF -- "$needle" "$gate" || {
                    echo "$gate: missing required text: $needle" >&2
                    exit 1
                  }
                done

                echo "ok: ''${#files[@]} markdown files free of full-flake-check land mandates"
                touch $out
              '';

            activation-lib =
              let
                failures = pkgs.lib.runTests (import ./lib/activation-tests.nix { inherit (pkgs) lib; });
              in
              pkgs.runCommand "check-activation-lib" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  "echo ${pkgs.lib.escapeShellArg (builtins.toJSON failures)} >&2; exit 1"
              );

            activation-behavior =
              let
                sectionFile = pkgs.writeText "demo-section.sh" (
                  (import ./lib/activation.nix { }).mkActivationSection {
                    tag = "demo";
                    headline = "checking";
                    body = ''
                      act_ok "all good"
                      act_warn 'careful %s \ $HOME'
                      act_fail "broke"
                      act_info "fyi"
                    '';
                  }
                );
              in
              pkgs.runCommand "check-activation-behavior" { } ''
                set -euo pipefail
                # Policy: color defaults ON; NO_COLOR is the only off-switch.
                # Even though runCommand stdout is a pipe (no TTY) and
                # CLICOLOR_FORCE is unset, color MUST be emitted because NO_COLOR
                # is unset. This is precisely what makes nix-darwin's `env -i`
                # system activation (where CLICOLOR_FORCE/TTY can never be seen)
                # come out colored.
                plain=$(LC_CTYPE=UTF-8 ${pkgs.bash}/bin/bash ${sectionFile})
                printf '%s\n' "$plain"
                if ! printf '%s' "$plain" | grep -q $'\033\[32m'; then echo "FAIL: no green by default (color must be on unless NO_COLOR)"; exit 1; fi
                if ! printf '%s' "$plain" | grep -q '✓'; then echo "FAIL: missing UTF-8 glyph"; exit 1; fi
                # Also exercise the home-manager activation envelope: home.activation
                # runs each block under `bash -eu -o pipefail`. The section must
                # behave identically there (e.g. nounset must not trip on the
                # color/glyph guards). Assert byte-identical output to the plain run.
                envelope=$(LC_CTYPE=UTF-8 ${pkgs.bash}/bin/bash -eu -o pipefail ${sectionFile})
                if [ "$envelope" != "$plain" ]; then echo "FAIL: hm activation envelope output differs"; exit 1; fi
                # CLICOLOR_FORCE is no longer consulted (color is on regardless);
                # kept as a regression guard that setting it does not break output.
                forced=$(CLICOLOR_FORCE=1 LC_CTYPE=UTF-8 ${pkgs.bash}/bin/bash ${sectionFile})
                if ! printf '%s' "$forced" | grep -q $'\033\[32m'; then echo "FAIL: no green with CLICOLOR_FORCE"; exit 1; fi
                # NO_COLOR must win over CLICOLOR_FORCE.
                nocolor=$(NO_COLOR=1 CLICOLOR_FORCE=1 LC_CTYPE=UTF-8 ${pkgs.bash}/bin/bash ${sectionFile})
                if printf '%s' "$nocolor" | grep -q $'\033'; then echo "FAIL: NO_COLOR did not win over CLICOLOR_FORCE"; exit 1; fi
                # ASCII fallback when locale is not UTF-8.
                ascii=$(LC_ALL=C LC_CTYPE=C ${pkgs.bash}/bin/bash ${sectionFile})
                if ! printf '%s' "$ascii" | grep -q '\[OK\]'; then echo "FAIL: no ASCII marker"; exit 1; fi
                if printf '%s' "$ascii" | grep -q '✓'; then echo "FAIL: glyph leaked into ASCII mode"; exit 1; fi
                # Arbitrary message stays literal (%, backslash, $).
                if ! printf '%s' "$plain" | grep -F 'careful %s \ $HOME' >/dev/null; then echo "FAIL: msg not literal"; exit 1; fi
                touch $out
              '';

            # Rev-independence check: same src at two different self.rev values
            # must produce the same script drvPath. See ADR 0006.
            bash-version-rev-independent = import ./lib/bash-builders-version-tests.nix { inherit pkgs; };

            # Forces an mkBashScript fixture's `.check` to build so `nix flake check`
            # exercises the assembled-artifact floor smoke + SCRIPT_UNDER_TEST path
            # (bead pg2-28wwb).
            bash-builders-artifact-smoke = import ./lib/bash-builders-smoke-tests.nix { inherit pkgs; };

            # Config-injection safety: metacharacter values are escaped, not
            # executed, and non-identifier keys fail at eval (pg2-92603).
            bash-config-injection = import ./lib/bash-builders-injection-tests.nix { inherit pkgs; };

            # mkGoBinary must MERGE a partial `completions` override over the
            # all-true defaults, not replace the whole attrset (bead pg2-beppe).
            # Forcing the probe derivation's drvPath forces the postInstall
            # interpolation that reads completions'.{bash,zsh,fish} — the pre-fix
            # "replace" behavior threw "attribute 'bash' missing" here — while the
            # pure merge asserts the untouched shells stay enabled.
            go-builders-completions-merge =
              let
                probe = goBuilders.mkGoBinary {
                  name = "completions-probe";
                  src = ./modules/pn;
                  gomod2nixToml = ./modules/pn/gomod2nix.toml;
                  subPackages = [ "cmd/pn" ];
                  completions = {
                    fish = false;
                  }; # partial override — bash/zsh must survive
                };
                instantiates = (builtins.tryEval probe.drvPath).success;
                merged = goBuilders.completionDefaults // {
                  fish = false;
                };
                ok = instantiates && merged.bash && merged.zsh && !merged.fish;
              in
              pkgs.runCommand "check-go-builders-completions-merge" { } (
                if ok then
                  "touch $out"
                else
                  "echo 'mkGoBinary partial completions not merged over defaults (bead pg2-beppe)' >&2; exit 1"
              );

            # mkGoApp's `version` is derived (baseVersion + digest); its open
            # `...` arg set used to SILENTLY discard a caller-passed `version`.
            # It must now throw instead (bead pg2-zvt37).
            go-builders-app-rejects-version =
              let
                rejected =
                  !(builtins.tryEval (
                    goBuilders.mkGoApp {
                      pname = "reject-version-probe";
                      src = ./modules/pn;
                      gomod2nixToml = ./modules/pn/gomod2nix.toml;
                      subPackages = [ "cmd/pn" ];
                      version = "9.9.9"; # illegal: version is derived, use baseVersion
                    }
                  )).success;
              in
              pkgs.runCommand "check-go-builders-app-rejects-version" { } (
                if rejected then
                  "touch $out"
                else
                  "echo 'mkGoApp silently accepted a caller-passed version (bead pg2-zvt37)' >&2; exit 1"
              );

            # mkGoApp / mkGoBinary default `doCheck` to false (gomod2nix defaults
            # it to true), so package builds no longer run a second compile plus
            # `go test`; the test gate is each module's mkGoTest check (operator
            # ruling 2026-10-01, bead pg2-pla9d.2). Eval-only: reads the
            # derivations' `doCheck` attribute and compares drvPaths, builds
            # nothing. Asserts:
            #   - the default is false for mkGoApp and for mkGoBinary;
            #   - an explicit `doCheck = true` reaches the derivation, both on
            #     mkGoApp and threaded through mkGoBinary's closed arg set;
            #   - an explicit `doCheck = false` yields the SAME drvPath as the
            #     default, so callers that already passed it (e.g.
            #     agent-support's claude-extended-tool-approver) keep their hash;
            #   - mkGoLint / mkGoTest still set `doCheck = false` (they replace
            #     buildPhase and run nothing in a check phase).
            go-builders-docheck-default =
              let
                appArgs = {
                  pname = "docheck-probe";
                  src = ./modules/pn;
                  gomod2nixToml = ./modules/pn/gomod2nix.toml;
                  subPackages = [ "cmd/pn" ];
                };
                binArgs = {
                  name = "docheck-probe";
                  src = ./modules/pn;
                  gomod2nixToml = ./modules/pn/gomod2nix.toml;
                  subPackages = [ "cmd/pn" ];
                };
                app = goBuilders.mkGoApp appArgs;
                appOn = goBuilders.mkGoApp (appArgs // { doCheck = true; });
                appOff = goBuilders.mkGoApp (appArgs // { doCheck = false; });
                bin = goBuilders.mkGoBinary binArgs;
                binOn = goBuilders.mkGoBinary (binArgs // { doCheck = true; });
                binOff = goBuilders.mkGoBinary (binArgs // { doCheck = false; });
                lint = goBuilders.mkGoLint {
                  src = ./modules/pn;
                  gomod2nixToml = ./modules/pn/gomod2nix.toml;
                  config = ./.golangci.yml;
                };
                lintWithVet = goBuilders.mkGoLint {
                  src = ./modules/pn;
                  gomod2nixToml = ./modules/pn/gomod2nix.toml;
                  config = ./.golangci.yml;
                  checkTools = [ goBuilders.pgGoVet ];
                };
                test = goBuilders.mkGoTest {
                  src = ./modules/pn;
                  gomod2nixToml = ./modules/pn/gomod2nix.toml;
                };
                cases = {
                  "mkGoApp default is doCheck = false" = app.doCheck == false;
                  "mkGoApp doCheck = true reaches the derivation" = appOn.doCheck == true;
                  "mkGoApp explicit doCheck = false keeps the default drvPath" = appOff.drvPath == app.drvPath;
                  "mkGoBinary default is doCheck = false" = bin.doCheck == false;
                  "mkGoBinary doCheck = true reaches mkGoApp's derivation" = binOn.doCheck == true;
                  "mkGoBinary explicit doCheck = false keeps the default drvPath" = binOff.drvPath == bin.drvPath;
                  "mkGoLint still sets doCheck = false" = lint.doCheck == false;
                  "mkGoLint without checkTools has the same drvPath as checkTools = [ pgGoVet ]" =
                    lintWithVet.drvPath == lint.drvPath;
                  "mkGoTest still sets doCheck = false" = test.doCheck == false;
                };
                failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) cases);
              in
              pkgs.runCommand "check-go-builders-docheck-default" { } (
                if failed == [ ] then
                  "touch $out"
                else
                  ''
                    echo 'mkGoApp/mkGoBinary doCheck default broken (bead pg2-pla9d.2). Failed:' >&2
                    ${lib.concatMapStringsSep "\n" (n: "echo ${lib.escapeShellArg "  - ${n}"} >&2") failed}
                    exit 1
                  ''
              );

            # mkGoBinary's arg set is CLOSED and its mkGoApp call explicit, so
            # `baseVersion`, `ldflags` and `env` were unreachable from a
            # mkGoBinary consumer entirely — a release build could never carry a
            # real semver, and a consumer's `-s -w` / `CGO_ENABLED=0` were
            # SILENTLY dropped (bead tc-5lxy.26). This check proves all three now
            # reach the build, on a REAL build rather than by eyeballing eval.
            #
            # It is NOT an ADR 0006 exception: assertion 1 pins the version to
            # `2.1.0-<8hex>`, i.e. the per-source digest is STILL appended, so a
            # bare `2.1.0` (or any repo-git-rev version) fails the check.
            #
            # Baselines that make the last two assertions differential rather
            # than vacuous, measured on this repo's own `pn` (which passes
            # neither knob -- probe its `bin/.pn-wrapped`, since `bin/pn` is the
            # bash wrapper): `go version -m` reports `CGO_ENABLED=1`, and
            # `go tool nm` reports 8496 DEFINED symbols including `main.main`,
            # against 0 and none for the stripped probe.
            #
            # EVERY ASSERTION HERE MUST BE PLATFORM-PORTABLE, AND `file` OUTPUT
            # IS NOT (bd pg2-lpkxm). This check originally asserted that `file`
            # said "statically linked" (for `CGO_ENABLED=0`) and ", stripped"
            # (for `ldflags`), baselined against Linux `file` output. On
            # aarch64-darwin the probe's `file` line is
            # `Mach-O 64-bit executable arm64` (`pkgs.file` in the sandbox spells
            # it `Mach-O 64-bit arm64 executable, flags:<|DYLDLINK|PIE>`) and so
            # contains NEITHER string: the first assertion failed and the second
            # would have failed immediately after it, breaking `nix flake check`
            # for the whole repo on this system. The linkage assertion is also
            # UNSATISFIABLE on darwin rather than merely mismeasured -- there is
            # no static libSystem, so a Go binary is always dynamically linked
            # there whatever `CGO_ENABLED` is -- and it was redundant besides:
            # assertion 3 below reads Go's OWN recorded build setting, which is
            # authoritative on every platform and differential against the `pn`
            # baseline. So it is gone, and MUST NOT be reintroduced. The
            # `ldflags` assertion is NOT redundant (`-s -w` is not recorded in
            # the build settings), so it is kept and asked portably.
            #
            # `nm` is the wrong tool for that and MUST NOT be substituted for
            # `go tool nm`: on a stripped Mach-O it still lists the 58 undefined
            # dynamic-linker imports that `-s -w` does not remove, so it reports
            # symbols for a binary that has no symbol table.
            go-builders-binary-passthrough =
              let
                probe = goBuilders.mkGoBinary {
                  # Must match the installed exe name: `subPackages = [ "." ]`
                  # on module `example.com/goversion` installs
                  # $out/bin/goversion, and mkGoBinary's postInstall + meta
                  # address $out/bin/<name>.
                  name = "goversion";
                  src = ./lib/tests/fixtures/goversion;
                  gomod2nixToml = ./lib/tests/fixtures/goversion/gomod2nix.toml;
                  subPackages = [ "." ];
                  baseVersion = "2.1.0";
                  ldflags = [ "-s -w" ];
                  env.CGO_ENABLED = 0;
                  # The man page / completion half of mkGoBinary is covered by
                  # go-builders-completions-merge; disabling it here keeps this
                  # check about the three forwarded arguments (and keeps the
                  # fixture free of a CLI framework).
                  manPage = false;
                  completions = {
                    bash = false;
                    zsh = false;
                    fish = false;
                  };
                };
              in
              pkgs.runCommand "check-go-builders-binary-passthrough"
                {
                  # `pkgs.file` is deliberately NOT here: every assertion below
                  # asks Go's own tooling, for the portability reason in the
                  # header. Re-adding it is the signal that a `file`-output
                  # assertion is creeping back in.
                  nativeBuildInputs = [ pkgs.go ];
                  inherit probe;
                  inherit (probe) version;
                }
                ''
                  set -euo pipefail
                  bin="$probe/bin/goversion"

                  # 1. baseVersion is honored AND the ADR 0006 source digest is
                  #    still appended.
                  echo "derivation version: $version"
                  printf '%s' "$version" | grep -Eq '^2\.1\.0-[0-9a-f]{8}$' || {
                    echo "FAIL: derivation version '$version' does not match ^2\.1\.0-[0-9a-f]{8}\$ (baseVersion not forwarded, or the digest was dropped)" >&2
                    exit 1
                  }

                  # 2. that same string reached the linker: the binary prints
                  #    main.Version, which mkGoApp injects with -X.
                  runtime="$("$bin")"
                  echo "runtime version: $runtime"
                  [ "$runtime" = "$version" ] || {
                    echo "FAIL: binary reports '$runtime' but the derivation version is '$version'" >&2
                    exit 1
                  }

                  # 3/4. Go's embedded build settings.
                  export HOME="$TMPDIR"
                  buildinfo="$(go version -m "$bin")"
                  printf '%s\n' "$buildinfo"
                  printf '%s\n' "$buildinfo" | grep -q 'CGO_ENABLED=0' || {
                    echo "FAIL: env.CGO_ENABLED = 0 did not reach the build (pn's baseline is CGO_ENABLED=1)" >&2
                    exit 1
                  }

                  # 5. `-s -w` is not recorded in Go's build settings, so the
                  #    absence of the symbol table is the observable proof the
                  #    caller's ldflags reached the linker. `go tool nm` lists
                  #    DEFINED symbols only for a binary that still has one, so
                  #    `main.main` -- which every Go program defines, and which
                  #    assertion 2 just proved is present at LINK time by running
                  #    the -X-injected version -- is absent exactly when `-s`
                  #    applied. See the header for why this is not `file` or `nm`.
                  echo "defined symbols: $(go tool nm "$bin" | grep -cv ' U ' || true)"
                  if go tool nm "$bin" | grep -q 'main\.main'; then
                    echo "FAIL: binary retains the main.main symbol, so ldflags = [ \"-s -w\" ] were dropped" >&2
                    exit 1
                  fi

                  touch $out
                '';

            # Python builder checks (uv2nix, ADR 0022). Each test file imports the
            # builder DIRECTLY and so MUST receive the 3 uv2nix inputs (the outer
            # currying stage) or `nix flake check` fails at eval.

            # AC1 (ADR 0011): the nvd-visible derivation version is 0.0.0-<digest>,
            # stamped on the wrapper. Eval-only (does not force loadWorkspace).
            python-version-digest = import ./lib/python-package-version-tests.nix {
              inherit pkgs;
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };

            # D1 headline proof: the shipped closure equals uv.lock, not incidental
            # nixpkgs versions (six pinned 1.16.0 vs nixpkgs 1.17.0). Also asserts
            # the relocated runtime version stamp took (AC2/AC3 Tier-1 slice).
            python-lock-version-drift = import ./lib/python-package-drift-tests.nix {
              inherit pkgs;
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };

            # Lock-driven resolution (beads pg2-gjwpl -> pg2-r4cfy): a dep absent
            # from nixpkgs by name (eventsourcing) resolves from uv.lock and
            # imports. The fail-loud NEGATIVE is deferred to the Tier-2/3 follow-up
            # (see the test file header).
            python-resolve-lock-driven = import ./lib/python-package-resolve-tests.nix {
              inherit pkgs;
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };

            # D2: the agent-support shape (instantiate factory, no app/lock) still
            # evaluates after currying.
            python-factory-currying-eval = import ./lib/python-factory-currying-tests.nix {
              inherit pkgs;
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };

            # sdist build-path (ADR 0022, bead pg2-abgyl): a wheel-less dep
            # (termcolor==1.1.0) forces uv2nix through the sdist build +
            # pyproject-build-systems overlay — the path the wheel-shipping
            # fixtures (six/eventsourcing) never exercise. Builds + imports it.
            python-sdist-build-path = import ./lib/python-package-sdist-tests.nix {
              inherit pkgs;
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };

            # Fail-loud NEGATIVE (ADR 0022): a missing / unparseable uv.lock must
            # FAIL the build attempt with a clear error, never fall back silently.
            # Tier-2/3 build-attempt (passes only because the attempt fails); see
            # the test file header.
            python-lock-fail-loud = import ./lib/python-package-negative-tests.nix {
              inherit pkgs;
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };

            # Pinned-Python drift guard fixture tests (real ripgrep): the clean
            # fixture passes and each pin shape / allowlist defect fails.
            no-pinned-python-tests = import ./lib/no-pinned-python-tests.nix { inherit pkgs; };

            # Full Go test gate for pn: runs `go test ./...` UNSCOPED over the whole
            # module (cmd/* + internal/*). The pn *package* build pins
            # subPackages=[cmd/pn], which scopes gomod2nix's check hook and would
            # skip the internal/* suite — so the real test gate is a dedicated
            # mkGoTest, NOT the package build (bead pg2-2jqj0). git+nix are supplied
            # for the tests that shell out to them.
            pn-go-tests = goBuilders.mkGoTest {
              pname = "pn";
              src = ./modules/pn;
              gomod2nixToml = ./modules/pn/gomod2nix.toml;
              testDeps = [
                pkgs.git
                pkgs.nix
              ];
            };

            # Real-binary gate for pn: the cmd/pn tests that build and drive the real pn
            # binary (`cli_realbin_test.go`, `sigterm_realbin_test.go`,
            # `//go:build realbin`; about 9 s at idle, each spawning pn plus git) are
            # integration tests, so they sit outside the unit gate `pn-go-tests` and run
            # here (ADR 0024). The binary is built once by TestMain under this tag.
            # .golangci.yml `run.build-tags` MUST list the tag.
            pn-realbin-tests = goBuilders.mkGoTest {
              pname = "pn-realbin";
              src = ./modules/pn;
              gomod2nixToml = ./modules/pn/gomod2nix.toml;
              testDeps = [
                pkgs.git
              ];
              testFlags = [
                "-tags"
                "realbin"
                "-count=1"
                "-run"
                "TestIntegration_"
              ];
            };

            # Full Go test gate for pjira (explicit mkGoTest so it stays real even if
            # pjira ever grows a second cmd/* entrypoint — mirrors pn-go-tests).
            pjira-go-tests = goBuilders.mkGoTest {
              pname = "pjira";
              src = ./modules/jira;
              gomod2nixToml = ./modules/jira/gomod2nix.toml;
            };

            # Full Go test gate for pg-nix-log-wrapped (own go.mod). The package
            # build runs no tests (doCheck defaults to false), so this check is
            # the real gate. It needs no testDeps: the process-level tests
            # re-execute the test binary as the wrapper and as a fake nix, and
            # the real-nix canary skips itself inside a nix builder
            # (NIX_BUILD_TOP) and wherever nix is absent.
            #
            # Its source is widened (Pattern B: lib.fileset rooted at ./modules,
            # modRoot = the module) to carry ONE file of pn's: the golden argv pn
            # produces for the user build step (bead pg2-sdbhh4.9). The wrapper's
            # contract test (cmd/pg-nix-log-wrapped/contract_test.go) feeds it to
            # config.ParseArgs and to the real wrapper binary, and pn's
            # exec/wrap_test.go asserts its generated argv equals the same file, so
            # neither side can drift alone. The test FAILS, never skips, when the
            # file is missing from this source.
            pg-nix-log-wrapped-go-tests = goBuilders.mkGoTest {
              pname = "pg-nix-log-wrapped";
              src = lib.fileset.toSource {
                root = ./modules;
                fileset = lib.fileset.unions [
                  ./modules/pg-nix-log-wrapped
                  ./modules/pn/internal/exec/testdata/wrapper-user-build-argv.golden
                ];
              };
              modRoot = "pg-nix-log-wrapped";
              gomod2nixToml = ./modules/pg-nix-log-wrapped/gomod2nix.toml;
            };

            # Full Go test gate for pg-go-mutate-tui (own go.mod, cmd/* +
            # internal/*). Its mkGoBinary build sets no subPackages, so until
            # mkGoApp/mkGoBinary defaulted doCheck to false (bead pg2-pla9d.2)
            # the package's own check phase was its only test gate; this check
            # replaces it. go is on PATH via buildGoApplication, which
            # cmd/pg-go-mutate-tui/main_test.go needs for its `go build`.
            pg-go-mutate-tui-go-tests = goBuilders.mkGoTest {
              pname = "pg-go-mutate-tui";
              src = ./modules/pg-go-mutate/pg-go-mutate-tui;
              gomod2nixToml = ./modules/pg-go-mutate/pg-go-mutate-tui/gomod2nix.toml;
            };

            # pg-go-vet: whole-module checker (first rule `scrapepath`: nothing a
            # metrics scrape runs may block). Its own go.mod and gomod2nix.toml
            # pin golang.org/x/tools. `pg-go-vet` builds the command; the tests
            # below load the testdata/ fixture modules offline.
            pg-go-vet = goBuilders.mkGoApp {
              pname = "pg-go-vet";
              src = ./modules/pg-go-vet;
              gomod2nixToml = ./modules/pg-go-vet/gomod2nix.toml;
              subPackages = [ "cmd/pg-go-vet" ];
            };
            pg-go-vet-go-tests = goBuilders.mkGoTest {
              pname = "pg-go-vet";
              src = ./modules/pg-go-vet;
              gomod2nixToml = ./modules/pg-go-vet/gomod2nix.toml;
            };

            # golangci-lint over each Go module, run OFFLINE via gomod2nix's
            # vendored dep env so it passes in the no-network `nix flake check`
            # sandbox (bead pg2-6wly). Replaces the old network-dependent
            # golangci-lint pre-commit hook, which fetched deps from proxy.golang.org
            # and failed under sandbox=true. Both modules lint against the repo-root
            # .golangci.yml (passed explicitly — it lives outside the module src).
            pn-golangci = goBuilders.mkGoLint {
              pname = "pn";
              src = ./modules/pn;
              gomod2nixToml = ./modules/pn/gomod2nix.toml;
              config = ./.golangci.yml;
            };
            pjira-golangci = goBuilders.mkGoLint {
              pname = "pjira";
              src = ./modules/jira;
              gomod2nixToml = ./modules/jira/gomod2nix.toml;
              config = ./.golangci.yml;
            };
            pg-nix-log-wrapped-golangci = goBuilders.mkGoLint {
              pname = "pg-nix-log-wrapped";
              src = ./modules/pg-nix-log-wrapped;
              gomod2nixToml = ./modules/pg-nix-log-wrapped/gomod2nix.toml;
              config = ./.golangci.yml;
            };

            # overlays.default MUST expose pkgs.pg-nix-log-wrapped: the pn
            # telemetry home-manager option defaults its wrapperPath to
            # lib.getExe pkgs.pg-nix-log-wrapped, which fails at eval in any
            # consumer whose overlay set lacks the entry. Lazy attribute check
            # only; nothing is built.
            pg-nix-log-wrapped-overlay-entry =
              let
                applied = self.overlays.default pkgs pkgs;
              in
              if applied ? pg-nix-log-wrapped then
                pkgs.runCommand "pg-nix-log-wrapped-overlay-entry" { } "touch $out"
              else
                throw "overlays.default does not expose pg-nix-log-wrapped";

            # overlays.default MUST expose pkgs.pg-nix-shim: the shim modules
            # default their `package` option to it. Lazy attribute check only.
            pg-nix-shim-overlay-entry =
              let
                applied = self.overlays.default pkgs pkgs;
              in
              if applied ? pg-nix-shim then
                pkgs.runCommand "pg-nix-shim-overlay-entry" { } "touch $out"
              else
                throw "overlays.default does not expose pg-nix-shim";

            # The shim package holds exactly bin/nix and bin/darwin-rebuild,
            # both symlinks whose target's final component is pg-nix-log-wrapped
            # and resolves to an executable file.
            pg-nix-shim-package =
              pkgs.runCommand "pg-nix-shim-package"
                {
                  shim = self.packages.${system}.pg-nix-shim;
                }
                ''
                  fail() { echo "pg-nix-shim-package: $*" >&2; exit 1; }
                  [ "$(find "$shim" -mindepth 1 -maxdepth 1 | sort)" = "$shim/bin" ] \
                    || fail "package root must contain only bin"
                  [ "$(ls -A "$shim/bin" | sort | tr '\n' ' ')" = "darwin-rebuild nix " ] \
                    || fail "bin must contain exactly nix and darwin-rebuild"
                  for n in nix darwin-rebuild; do
                    l="$shim/bin/$n"
                    [ -L "$l" ] || fail "$n is not a symlink"
                    t="$(readlink "$l")"
                    [ "$(basename "$t")" = pg-nix-log-wrapped ] \
                      || fail "$n target final component is not pg-nix-log-wrapped: $t"
                    [ -f "$l" ] && [ -x "$l" ] || fail "$n does not resolve to an executable file"
                  done
                  touch $out
                '';

            # Pattern-B regression guard for the Go builders (bead pg2-sjxhy).
            # base has no Pattern-B (local `replace`) module of its own, so
            # mkGoLint/mkGoTest's modRoot forwarding would otherwise be validated
            # only downstream. These three checks exercise the local-replace path
            # in base's OWN flake check via the lib/tests/fixtures/patternb fixture
            # (moda imports sibling modb through `replace => ../modb`, so the
            # builder must cd into modRoot="moda" with modb resolved alongside).
            # They are RED before the modRoot fix — golangci-lint / go test run at
            # the fileset root, which has no go.mod ("directory prefix . does not
            # contain main module") — and GREEN after. The -build check pins
            # mkGoApp (already correct) so the whole builder family stays covered.
            # It opts back into `doCheck = true` (mkGoApp defaults it to false,
            # bead pg2-pla9d.2) so base's own flake check keeps exercising the
            # mkGoApp check-phase path (moda has a main_test.go in its "."
            # subPackage) that opted-in consumers rely on.
            go-builders-patternb-lint = goBuilders.mkGoLint {
              pname = "patternb-fixture";
              src = goPatternBFixtureSrc;
              modRoot = "moda";
              gomod2nixToml = ./lib/tests/fixtures/patternb/moda/gomod2nix.toml;
              config = ./.golangci.yml;
            };
            go-builders-patternb-test = goBuilders.mkGoTest {
              pname = "patternb-fixture";
              src = goPatternBFixtureSrc;
              modRoot = "moda";
              gomod2nixToml = ./lib/tests/fixtures/patternb/moda/gomod2nix.toml;
            };
            go-builders-patternb-build = goBuilders.mkGoApp {
              pname = "patternb-fixture";
              src = goPatternBFixtureSrc;
              modRoot = "moda";
              gomod2nixToml = ./lib/tests/fixtures/patternb/moda/gomod2nix.toml;
              subPackages = [ "." ];
              doCheck = true;
            };

            # mkGoLint `checkTools` (pg-go-vet wiring): over the Pattern-B
            # lib/tests/fixtures/pgovet fixtures (the clean module reaches a local
            # replace stub of x), a bad module with `checkTools = [ pgGoVet ]` MUST
            # fail the lint derivation with a `scrapepath:` diagnostic in its log,
            # the same module with `checkTools = [ ]` MUST build, and the clean
            # module MUST build with the tool on.
            test-mkgolint-checktools =
              let
                src = lib.fileset.toSource {
                  root = ./lib/tests/fixtures/pgovet;
                  fileset = ./lib/tests/fixtures/pgovet;
                };
                lintOf =
                  modRoot: checkTools:
                  goBuilders.mkGoLint {
                    pname = "pgovet-${modRoot}";
                    inherit src modRoot checkTools;
                    gomod2nixToml = ./lib/tests/fixtures/pgovet + "/${modRoot}/gomod2nix.toml";
                    config = ./.golangci.yml;
                  };
                badWithTool = pkgs.testers.testBuildFailure (lintOf "bad" [ goBuilders.pgGoVet ]);
                badNoTool = lintOf "bad" [ ];
                # P6: no checkTools argument at all, so the default applies.
                badDefault = pkgs.testers.testBuildFailure (
                  goBuilders.mkGoLint {
                    pname = "pgovet-bad-default";
                    inherit src;
                    modRoot = "bad";
                    gomod2nixToml = ./lib/tests/fixtures/pgovet/bad/gomod2nix.toml;
                    config = ./.golangci.yml;
                  }
                );
                cleanWithTool = lintOf "clean" [ goBuilders.pgGoVet ];
              in
              pkgs.runCommand "check-mkgolint-checktools"
                {
                  inherit
                    badNoTool
                    cleanWithTool
                    badWithTool
                    badDefault
                    ;
                }
                ''
                  grep -F 'scrapepath:' $badWithTool/testBuildFailure.log
                  grep -F 'scrapepath:' $badDefault/testBuildFailure.log
                  touch $out
                '';

            # Go build cache env decoupling (ADR 0031, bead pg2-t8807). Eval-only:
            # forces derivation attributes and compares drvPaths, builds nothing.
            # The "source edits" are real fileset changes (a deleted non-test
            # source file in the package (tests are filtered out of the digest, so a
            # test edit would not change it), a deleted source file in the local-replace sibling), so
            # the package's src path, digest and `version` all change; the cache
            # env must not. Asserts:
            #   - the cache env drvPath is invariant under an edit in the package
            #     and under an edit in the sibling, while the package drvPath and
            #     version DO change (so the invariance is not vacuous);
            #   - ADR 0006 still holds: version = baseVersion-<8hex> and the
            #     package's own ldflags carry `-X main.Version=<version>`;
            #   - the cache env is the SAME derivation buildGoApplication restores
            #     from (passthru.goCacheEnv == drvAttrs.goCacheDir);
            #   - the local-replace root is dropped from the cache roots and the
            #     real dependency is kept, and the populate step is guarded (no
            #     `|| true` swallowing a failed root);
            #   - mkGoLint / mkGoTest build no cache env at all.
            go-builders-cache-env =
              let
                srcNoModaMain = goPatternBFixtureSrcOf (
                  lib.fileset.difference goPatternBFixtureFileset ./lib/tests/fixtures/patternb/moda/main.go
                );
                srcNoModbSource = goPatternBFixtureSrcOf (
                  lib.fileset.difference goPatternBFixtureFileset ./lib/tests/fixtures/patternb/modb/modb.go
                );
                app = goPatternBCacheApp goPatternBFixtureSrc;
                appModaEdit = goPatternBCacheApp srcNoModaMain;
                appModbEdit = goPatternBCacheApp srcNoModbSource;
                cacheEnv = app.passthru.goCacheEnv;
                lint = goBuilders.mkGoLint {
                  pname = "patternb-fixture";
                  src = goPatternBFixtureSrc;
                  modRoot = "moda";
                  gomod2nixToml = ./lib/tests/fixtures/patternb/moda/gomod2nix.toml;
                  config = ./.golangci.yml;
                };
                test = goBuilders.mkGoTest {
                  pname = "patternb-fixture";
                  src = goPatternBFixtureSrc;
                  modRoot = "moda";
                  gomod2nixToml = ./lib/tests/fixtures/patternb/moda/gomod2nix.toml;
                };
                fixtureToml = builtins.fromTOML (
                  builtins.readFile ./lib/tests/fixtures/patternb/moda/gomod2nix.toml
                );
                cases = {
                  "fixture toml carries a local-replace root AND a real dependency root" =
                    builtins.elem "example.com/modb" (fixtureToml.cachePackages or [ ])
                    && builtins.elem "github.com/spf13/pflag" (fixtureToml.cachePackages or [ ]);
                  "package edit changes the package version" = app.version != appModaEdit.version;
                  "package edit changes the package drvPath" = app.drvPath != appModaEdit.drvPath;
                  "sibling edit changes the package version" = app.version != appModbEdit.version;
                  "sibling edit changes the package drvPath" = app.drvPath != appModbEdit.drvPath;
                  "cache env drvPath invariant under a package edit" =
                    cacheEnv.drvPath == appModaEdit.passthru.goCacheEnv.drvPath;
                  "cache env drvPath invariant under a local-replace sibling edit" =
                    cacheEnv.drvPath == appModbEdit.passthru.goCacheEnv.drvPath;
                  "ADR 0006: version is baseVersion-<8hex>" =
                    builtins.match "0\\.0\\.0-[0-9a-f]{8}" app.version != null;
                  "ADR 0006: package ldflags carry -X main.Version=<version>" =
                    builtins.elem "-X main.Version=${app.version}" app.ldflags;
                  "passthru.goCacheEnv is the derivation goCacheDir restores from" =
                    toString app.passthru.goCacheEnv == toString app.drvAttrs.goCacheDir;
                  "cache env is a real derivation, not the empty default" =
                    cacheEnv ? drvPath && cacheEnv.name == "go-cache-env";
                  "local-replace root is dropped from the cache roots" =
                    !(lib.hasInfix "example.com/modb" cacheEnv.buildPhase);
                  "real dependency root is kept in the cache roots" =
                    lib.hasInfix "github.com/spf13/pflag" cacheEnv.buildPhase;
                  "populate step is re-run as a hard gate (no silent empty cache)" =
                    lib.hasInfix "go build -mod=vendor cache.go" cacheEnv.postBuild;
                  "populate step is bounded: preBuild exports GOFLAGS -p from NIX_BUILD_CORES" =
                    lib.hasInfix "NIX_BUILD_CORES" cacheEnv.preBuild && lib.hasInfix " -p=$_pg_cores" cacheEnv.preBuild;
                  "the -p bound is fail-open when NIX_BUILD_CORES is unset" =
                    lib.hasInfix "NIX_BUILD_CORES:-2" cacheEnv.preBuild;
                  "mkGoTest bounds go test with -p from NIX_BUILD_CORES" =
                    lib.hasInfix "NIX_BUILD_CORES" test.buildPhase && lib.hasInfix " -p=" test.buildPhase;
                  "mkGoLint builds no cache env" = lint.goCacheDir == "" && lint.disableGoCache == true;
                  "mkGoTest builds no cache env" = test.goCacheDir == "" && test.disableGoCache == true;
                };
                failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) cases);
              in
              pkgs.runCommand "check-go-builders-cache-env" { } (
                if failed == [ ] then
                  "touch $out"
                else
                  ''
                    echo 'mkGoApp Go cache env decoupling broken (ADR 0031, bead pg2-t8807). Failed:' >&2
                    ${lib.concatMapStringsSep "\n" (n: "echo ${lib.escapeShellArg "  - ${n}"} >&2") failed}
                    exit 1
                  ''
              );

            # The shipped pg-test-runner registry bounds Go test parallelism:
            # every go run template carries -p 4 -parallel 4, and only the go
            # language sets GOMAXPROCS=4 / GOMEMLIMIT=2GiB (a global value would
            # throttle Go daemons). Eval-only, over the SAME value the packaged
            # runner bakes in as its default config.
            pg-test-runner-go-bound =
              let
                cfg = import ./modules/pg-test-runner/config.nix;
                goLang = lib.findFirst (l: l.name == "go") null cfg.languages;
                others = builtins.filter (l: l.name != "go") cfg.languages;
                bounded =
                  argv:
                  let
                    i = lib.lists.findFirstIndex (a: a == "-p") null argv;
                  in
                  i != null
                  && builtins.elemAt argv (i + 1) == "4"
                  &&
                    lib.lists.take 2 (lib.lists.drop (i + 2) argv) == [
                      "-parallel"
                      "4"
                    ];
                cases = {
                  "go language is registered" = goLang != null;
                  "go unit template carries -p 4 -parallel 4" = bounded goLang.run.unit;
                  "go unit template spells the race detector as {race}, never a literal -race" =
                    builtins.elem "{race}" goLang.run.unit && !(builtins.elem "-race" goLang.run.unit);
                  "go labels template carries -p 4 -parallel 4" = bounded goLang.run.labels;
                  "go all template carries -p 4 -parallel 4" = bounded goLang.run.all;
                  "go run env sets GOMAXPROCS=4 and GOMEMLIMIT=2GiB" =
                    (goLang.env or { }) == {
                      GOMAXPROCS = "4";
                      GOMEMLIMIT = "2GiB";
                    };
                  "no other language sets a run env" = builtins.all (l: !(l ? env)) others;
                };
                failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) cases);
              in
              pkgs.runCommand "check-pg-test-runner-go-bound" { } (
                if failed == [ ] then
                  "touch $out"
                else
                  ''
                    echo 'pg-test-runner Go parallelism bound broken. Failed:' >&2
                    ${lib.concatMapStringsSep "\n" (n: "echo ${lib.escapeShellArg "  - ${n}"} >&2") failed}
                    exit 1
                  ''
              );

            # The cache env must actually carry a populated Go build cache. With
            # an empty / all-failed `cachePackages` the tarball is ~100 bytes and
            # every build silently compiles cold; with this fixture's roots
            # (std plus pflag) it is multiple MiB. Builds the fixture's cache env,
            # so unlike go-builders-cache-env this one runs `go build`.
            go-builders-cache-env-tarball =
              let
                cacheEnv = (goPatternBCacheApp goPatternBFixtureSrc).passthru.goCacheEnv;
                roots =
                  (builtins.fromTOML (builtins.readFile ./lib/tests/fixtures/patternb/moda/gomod2nix.toml))
                  .cachePackages or [ ];
              in
              assert lib.assertMsg (roots != [ ])
                "go-builders-cache-env-tarball: fixture has no cachePackages, so the size assertion would be vacuous";
              pkgs.runCommand "check-go-builders-cache-env-tarball" { inherit cacheEnv; } ''
                tarball="$cacheEnv/cache.tar.zst"
                size=$(wc -c < "$tarball")
                echo "cache tarball: $size bytes (${toString (builtins.length roots)} cachePackages roots)"
                if [ "$size" -le 1048576 ]; then
                  echo "FAIL: cache tarball is $size bytes (<= 1 MiB) although cachePackages is non-empty; the cache env is effectively empty (ADR 0031)" >&2
                  exit 1
                fi
                touch $out
              '';

            # mkGoApp excludes `*_test.go` files and `testdata/` directories from
            # its source and digest unless `doCheck = true` (ADR 0006 amendment).
            # Eval-only drvPath comparisons over lib/tests/fixtures/gotestfilter,
            # which has test files and testdata/ at the root and nested:
            #   (a) a test-only or testdata-only edit leaves version and drvPath
            #       unchanged;
            #   (b) a non-test edit changes them;
            #   (c) with doCheck = true a test edit DOES change them (opt-out).
            go-builders-test-filter =
              let
                fx = ./lib/tests/fixtures/gotestfilter;
                allFiles = lib.fileset.toList fx;
                fullFileset = lib.fileset.fromSource (lib.sources.cleanSource fx);
                srcOf =
                  fileset:
                  lib.fileset.toSource {
                    root = fx;
                    inherit fileset;
                  };
                without = f: srcOf (lib.fileset.difference fullFileset f);
                appOf =
                  doCheck: src:
                  goBuilders.mkGoApp {
                    pname = "gotestfilter-fixture";
                    inherit src doCheck;
                    gomod2nixToml = fx + "/gomod2nix.toml";
                    subPackages = [ "." ];
                  };
                base = appOf false (srcOf fullFileset);
                noRootTest = appOf false (without (fx + "/main_test.go"));
                noNestedTest = appOf false (without (fx + "/pkg/pkg_test.go"));
                noRootTestdata = appOf false (without (fx + "/testdata"));
                noNestedTestdata = appOf false (without (fx + "/pkg/testdata"));
                noMain = appOf false (without (fx + "/main.go"));
                noPkg = appOf false (without (fx + "/pkg/pkg.go"));
                checkedBase = appOf true (srcOf fullFileset);
                checkedNoRootTest = appOf true (without (fx + "/main_test.go"));
                checkedNoTestdata = appOf true (without (fx + "/testdata"));
                same = a: b: a.version == b.version && a.drvPath == b.drvPath;
                differs = a: b: a.version != b.version && a.drvPath != b.drvPath;
                cases = {
                  "fixture really holds tests and testdata (non-vacuous)" =
                    builtins.length allFiles == 8
                    && builtins.elem (fx + "/pkg/testdata/data.txt") allFiles
                    && builtins.elem (fx + "/main_test.go") allFiles;
                  "(a) root _test.go edit leaves version and drvPath unchanged" = same base noRootTest;
                  "(a) nested _test.go edit leaves version and drvPath unchanged" = same base noNestedTest;
                  "(a) root testdata/ edit leaves version and drvPath unchanged" = same base noRootTestdata;
                  "(a) nested testdata/ edit leaves version and drvPath unchanged" = same base noNestedTestdata;
                  "(b) root non-test edit changes version and drvPath" = differs base noMain;
                  "(b) nested non-test edit changes version and drvPath" = differs base noPkg;
                  "(c) doCheck = true: _test.go edit changes version and drvPath" =
                    differs checkedBase checkedNoRootTest;
                  "(c) doCheck = true: testdata/ edit changes version and drvPath" =
                    differs checkedBase checkedNoTestdata;
                  "doCheck = true opts out of the filter (differs from the filtered package)" =
                    differs base checkedBase;
                };
                failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) cases);
              in
              pkgs.runCommand "check-go-builders-test-filter" { } (
                if failed == [ ] then
                  "touch $out"
                else
                  ''
                    echo 'mkGoApp test/testdata source filter broken. Failed:' >&2
                    ${lib.concatMapStringsSep "\n" (n: "echo ${lib.escapeShellArg "  - ${n}"} >&2") failed}
                    exit 1
                  ''
              );

            # (d) A non-test file that //go:embed's a testdata/ path must FAIL the
            # package build, since the filter removed the file: production code
            # MUST NOT depend on testdata. Real go build, under doCheck = false.
            go-builders-test-filter-embed =
              let
                fx = ./lib/tests/fixtures/goembedtestdata;
                app = goBuilders.mkGoApp {
                  pname = "goembedtestdata-fixture";
                  src = lib.fileset.toSource {
                    root = fx;
                    fileset = fx;
                  };
                  gomod2nixToml = fx + "/gomod2nix.toml";
                  subPackages = [ "." ];
                };
                failure = pkgs.testers.testBuildFailure app;
              in
              pkgs.runCommand "check-go-builders-test-filter-embed" { inherit failure; } ''
                log="$failure/testBuildFailure.log"
                if ! grep -q 'pattern testdata/data.txt: no matching files found' "$log"; then
                  echo "FAIL: build did not fail with the go:embed no-matching-files error; log:" >&2
                  cat "$log" >&2
                  exit 1
                fi
                touch $out
              '';

            # Eval checks for the pg-nix-shim modules (home-manager and nix-darwin),
            # both off by default. Proves: each evaluates with enable on and off;
            # the package default resolves through overlays.default; the generated
            # environment.etc."pg-nix-shim.json" source is a store path; the
            # generated systemPath lists the shim directory before
            # /run/current-system/sw/bin; the shim is not in systemPackages; and
            # each module assertion trips (the failing assertion list carries the
            # expected message AND forcing the assertions, as nix-darwin's
            # toplevel does, throws) when the bad case is forced. Narrow stubs
            # stand in for nix-darwin and home-manager (tests/pg-nix-shim-darwin-stubs.nix).
            pg-nix-shim-modules =
              let
                inherit (pkgs) lib;
                pkgsO = pkgs.extend self.overlays.default;
                shim = pkgsO.pg-nix-shim;
                shimBin = "${shim}/bin";
                sw = "/run/current-system/sw/bin";

                darwinEval =
                  extra:
                  lib.evalModules {
                    specialArgs = {
                      pkgs = pkgsO;
                    };
                    modules = [
                      (import ./tests/pg-nix-shim-darwin-stubs.nix {
                        inherit lib;
                        pkgs = pkgsO;
                      })
                      ./darwin/modules/pg-nix-shim
                    ]
                    ++ extra;
                  };
                failed = e: map (a: a.message) (lib.filter (a: !a.assertion) e.config.assertions);
                # What nix-darwin's system.build.toplevel does with failed assertions.
                forced =
                  e:
                  if failed e == [ ] then
                    true
                  else
                    throw "Failed assertions:\n${lib.concatMapStringsSep "\n" (m: "- ${m}") (failed e)}";
                throws = e: !(builtins.tryEval (builtins.deepSeq (forced e) true)).success;
                hasMsg = sub: e: lib.any (m: lib.hasInfix sub m) (failed e);
                enableOn = {
                  phillipgreenii.system.programs.pg-nix-shim = {
                    enable = true;
                    rootSpool = true;
                  };
                };
                removedEndpoint = darwinEval [
                  {
                    phillipgreenii.system.programs.pg-nix-shim = {
                      enable = true;
                      rootSpool = true;
                      rootEndpoint = "http://127.0.0.1:4318";
                    };
                  }
                ];

                off = darwinEval [ ];
                on = darwinEval [ enableOn ];
                onVerbs = darwinEval [
                  enableOn
                  { phillipgreenii.system.programs.pg-nix-shim.extraVerbs = [ "eval" ]; }
                ];
                onNoEndpoint = darwinEval [ { phillipgreenii.system.programs.pg-nix-shim.enable = true; } ];
                badOrder = darwinEval [
                  enableOn
                  {
                    environment.systemPath = lib.mkForce [
                      sw
                      shimBin
                    ];
                  }
                ];
                noShim = darwinEval [
                  enableOn
                  { environment.systemPath = lib.mkForce [ sw ]; }
                ];
                badEtcSource = darwinEval [
                  enableOn
                  { environment.etc."pg-nix-shim.json".source = lib.mkForce "/tmp/pg-nix-shim.json"; }
                ];
                badEtcDisabled = darwinEval [
                  enableOn
                  { environment.etc."pg-nix-shim.json".enable = lib.mkForce false; }
                ];

                etcSrc = e: toString e.config.environment.etc."pg-nix-shim.json".source;
                etcJson = e: builtins.fromJSON e.config.environment.etc."pg-nix-shim.json".text;
                entries = e: lib.splitString ":" e.config.environment.systemPath;

                homeEval =
                  extra:
                  lib.evalModules {
                    specialArgs = {
                      pkgs = pkgsO;
                    };
                    modules = [
                      {
                        options.home = {
                          file = lib.mkOption {
                            type = lib.types.attrsOf (
                              lib.types.submodule { options.source = lib.mkOption { type = lib.types.path; }; }
                            );
                            default = { };
                          };
                          packages = lib.mkOption {
                            type = lib.types.listOf lib.types.package;
                            default = [ ];
                          };
                        };
                        options.warnings = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          default = [ ];
                        };
                      }
                      # Two consumers pulling the same module in by path: must dedupe.
                      { imports = [ ./home/pg-nix-shim/default.nix ]; }
                      { imports = [ ./home/pg-nix-shim/default.nix ]; }
                    ]
                    ++ extra;
                  };
                hOff = homeEval [ ];
                hOn = homeEval [ { phillipgreenii.programs.pg-nix-shim.enable = true; } ];
                hVerbs = homeEval [
                  {
                    phillipgreenii.programs.pg-nix-shim = {
                      enable = true;
                      extraVerbs = [
                        "eval"
                        "fmt"
                      ];
                    };
                  }
                ];
                tomlOf = e: e.config.home.file.".config/pn/shim.toml".source;
              in
              if hOff.config.phillipgreenii.programs.pg-nix-shim.package != shim then
                throw "home package default does not resolve through overlays.default"
              else if off.config.phillipgreenii.system.programs.pg-nix-shim.package != shim then
                throw "darwin package default does not resolve through overlays.default"
              else if hOff.config.home.packages != [ ] || hOff.config.home.file != { } then
                throw "home module with enable off must add nothing"
              else if hOn.config.home.packages != [ shim ] then
                throw "home module enable did not add the shim to home.packages"
              else if hOn.config.home.file ? ".config/pn/shim.toml" then
                throw "home module must not write shim.toml without extraVerbs"
              else if !(hVerbs.config.home.file ? ".config/pn/shim.toml") then
                throw "home module did not write shim.toml for extraVerbs"
              else if
                off.config.environment.etc != { }
                || failed off != [ ]
                ||
                  off.config.environment.systemPath != lib.concatStringsSep ":" [
                    "$HOME/.nix-profile/bin"
                    sw
                    "/nix/var/nix/profiles/default/bin"
                    "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                  ]
              then
                throw "darwin module with enable off changed the evaluation"
              else if on.config.environment ? systemPackages then
                throw "darwin module must not touch environment.systemPackages"
              else if lib.head (entries on) != shimBin then
                throw "shim directory is not first on the generated systemPath: ${on.config.environment.systemPath}"
              else if
                lib.length (lib.filter (x: x == sw) (entries on)) != 1
                || lib.elemAt (entries on) 1 != "$HOME/.nix-profile/bin"
              then
                throw "darwin module disturbed the remaining systemPath entries"
              else if !(lib.hasPrefix "${builtins.storeDir}/" (etcSrc on)) then
                throw "environment.etc pg-nix-shim.json source is not a store path: ${etcSrc on}"
              else if on.config.environment.etc."pg-nix-shim.json".text != ''{"rootSpool":true}'' then
                throw "unexpected rendered /etc/pg-nix-shim.json text for rootSpool only"
              else if on.config.warnings != [ ] then
                throw "rootSpool only must not warn"
              else if
                !(hasMsg "pg-nix-shim.rootEndpoint was removed" removedEndpoint) || !(throws removedEndpoint)
              then
                throw "setting the removed rootEndpoint must fail evaluation with the removal message"
              else if
                etcJson onVerbs != {
                  rootSpool = true;
                  verbs = [ "eval" ];
                }
              then
                throw "unexpected /etc/pg-nix-shim.json content with extraVerbs"
              else if onNoEndpoint.config.environment.etc."pg-nix-shim.json".text != "{}" then
                throw "rootSpool unset must render no spool key"
              else if onNoEndpoint.config.warnings != [ ] then
                throw "neither option set must not warn"
              else if failed on != [ ] || !(forced on) then
                throw "assertions failed on a correct configuration"
              # Negative tests: each bad case must carry its message and throw.
              else if !(hasMsg "before ${sw}" badOrder) || !(throws badOrder) then
                throw "assertion (a) did not trip on a shim directory after ${sw}"
              else if !(hasMsg "before ${sw}" noShim) || !(throws noShim) then
                throw "assertion (a) did not trip when the shim directory is absent"
              else if !(hasMsg "not a symlink into" badEtcSource) || !(throws badEtcSource) then
                throw "assertion (b) did not trip on a non-store source"
              else if !(hasMsg "not a symlink into" badEtcDisabled) || !(throws badEtcDisabled) then
                throw "assertion (b) did not trip on a disabled entry"
              else if hasMsg "not a symlink into" badOrder || hasMsg "before ${sw}" badEtcSource then
                throw "assertions are not independent"
              else
                pkgs.runCommand "pg-nix-shim-modules"
                  {
                    toml = tomlOf hVerbs;
                    etc = etcSrc on;
                  }
                  ''
                    grep -qxF 'verbs = ["eval", "fmt"]' "$toml"
                    grep -qF 'rootSpool' "$etc"
                    case "$etc" in /nix/store/*) ;; *) echo "etc source not in store" >&2; exit 1 ;; esac
                    touch "$out"
                  '';

            # Hermetically verify the exported darwinModules.default (the aggregate
            # the machine actually imports) registers logSources.pn, and --
            # since pg-go-mutate-tui's darwin module now shares this same
            # aggregate -- its logSources/metricsTargets too.
            pn-logsources-registration =
              let
                eval = pkgs.lib.evalModules {
                  specialArgs = {
                    inherit pkgs;
                  };
                  modules = [
                    # nix-darwin stubs (environment.systemPath/etc, assertions) so the
                    # off-by-default pg-nix-shim module in the aggregate type-checks.
                    (import ./tests/pg-nix-shim-darwin-stubs.nix {
                      inherit (pkgs) lib;
                      inherit pkgs;
                    })
                    # Narrow stub: declares just enough of the support-apps observability
                    # surface for the pn and pg-go-mutate-tui modules to type-check
                    # standalone (the real options live in phillipgreenii-nix-support-apps).
                    # Mirrors that flake's crossFlakeOptionStubs.
                    {
                      options.phillipgreenii.observability = {
                        enable = pkgs.lib.mkEnableOption "observability (stub)";
                        logSources = pkgs.lib.mkOption {
                          type = pkgs.lib.types.attrsOf pkgs.lib.types.anything;
                          default = { };
                        };
                        metricsTargets = pkgs.lib.mkOption {
                          type = pkgs.lib.types.attrsOf (
                            pkgs.lib.types.submodule {
                              options.port = pkgs.lib.mkOption { type = pkgs.lib.types.port; };
                              options.noLaunchdJobReason = pkgs.lib.mkOption {
                                type = pkgs.lib.types.nullOr pkgs.lib.types.str;
                                default = null;
                              };
                            }
                          );
                          default = { };
                        };
                        prometheusRuleFiles = pkgs.lib.mkOption {
                          type = pkgs.lib.types.listOf pkgs.lib.types.path;
                          default = [ ];
                        };
                        alertRunbookDirs = pkgs.lib.mkOption {
                          type = pkgs.lib.types.attrsOf pkgs.lib.types.path;
                          default = { };
                        };
                      };
                      config.phillipgreenii.observability.enable = true;
                    }
                    ./darwin
                  ];
                };
                obs = eval.config.phillipgreenii.observability;
              in
              pkgs.runCommand "pn-logsources-registration" { } (
                if !(obs.logSources ? pn) then
                  throw "pn darwin module did not register logSources.pn"
                else if !(obs.logSources ? pg-go-mutate-tui) then
                  throw "pg-go-mutate-tui darwin module did not register logSources.pg-go-mutate-tui"
                else if (obs.metricsTargets.pg-go-mutate-tui or null) == null then
                  throw "pg-go-mutate-tui darwin module did not register metricsTargets.pg-go-mutate-tui"
                else if obs.metricsTargets.pg-go-mutate-tui.port != 9464 then
                  throw "pg-go-mutate-tui darwin module registered the wrong metrics port"
                else if (obs.metricsTargets.pg-go-mutate-tui.noLaunchdJobReason or "") == "" then
                  throw "pg-go-mutate-tui darwin module did not set metricsTargets.pg-go-mutate-tui.noLaunchdJobReason"
                else if
                  obs.prometheusRuleFiles != [ ./modules/pg-go-mutate/pg-go-mutate-tui/alerting/rules.yaml ]
                then
                  throw "pg-go-mutate-tui darwin module did not register its native rule file in prometheusRuleFiles"
                else if
                  obs.alertRunbookDirs != {
                    pg-go-mutate-tui = ./modules/pg-go-mutate/pg-go-mutate-tui/alerting/runbooks;
                  }
                then
                  throw "pg-go-mutate-tui darwin module did not register its runbook directory"
                else
                  "touch $out"
              );

            # Regression guard: the native rules MUST keep the plain expression of a noDataState: OK
            # rule, with no absence form (an idle period between TUI sessions is normal, not a paging
            # condition: the exporter is not running, so no samples exist, and that must never alert).
            pg-go-mutate-tui-alerting-nodata = pkgs.runCommand "pg-go-mutate-tui-alerting-nodata" { } ''
              if grep -q 'absent' ${./modules/pg-go-mutate/pg-go-mutate-tui/alerting/rules.yaml}; then
                echo "modules/pg-go-mutate/pg-go-mutate-tui/alerting/rules.yaml uses an absence form; an idle TUI must stay quiet" >&2
                exit 1
              fi
              touch $out
            '';

            # Hermetically verify home/pg-go-mutate-tui/default.nix actually
            # renders its `settings` option to a config.json file, and that
            # the configured keys survive into it. Narrow stub, mirroring
            # pn-logsources-registration above: this repo has no home-manager
            # flake input, so instead of a real activationPackage we declare
            # just enough of the xdg.configFile/home.packages surface for the
            # module to type-check and render standalone, then hand-realize
            # its `xdg.configFile` entries under $out/home-files -- the same
            # path a real home-manager build would produce.
            pg-go-mutate-tui-config-rendered =
              let
                eval = pkgs.lib.evalModules {
                  specialArgs = { inherit pkgs; };
                  modules = [
                    {
                      options = {
                        xdg.configHome = pkgs.lib.mkOption {
                          type = pkgs.lib.types.str;
                          default = ".config";
                        };
                        xdg.configFile = pkgs.lib.mkOption {
                          type = pkgs.lib.types.attrsOf (
                            pkgs.lib.types.submodule {
                              options.source = pkgs.lib.mkOption { type = pkgs.lib.types.path; };
                            }
                          );
                          default = { };
                        };
                        home.packages = pkgs.lib.mkOption {
                          type = pkgs.lib.types.listOf pkgs.lib.types.package;
                          default = [ ];
                        };
                      };
                      options.warnings = pkgs.lib.mkOption {
                        type = pkgs.lib.types.listOf pkgs.lib.types.str;
                        default = [ ];
                      };
                    }
                    ./home/pg-go-mutate-tui/default.nix
                    {
                      config.phillipgreenii.programs.pg-go-mutate-tui = {
                        enable = true;
                        settings.concurrency = 3;
                      };
                    }
                  ];
                };
                renderedFile = eval.config.xdg.configFile."pg-go-mutate-tui/config.json".source;
              in
              pkgs.runCommand "pg-go-mutate-tui-config-rendered" { inherit renderedFile; } ''
                mkdir -p "$out/home-files/.config/pg-go-mutate-tui"
                ln -s "$renderedFile" "$out/home-files/.config/pg-go-mutate-tui/config.json"
                cat "$out/home-files/.config/pg-go-mutate-tui/config.json"
                grep -q '"concurrency": 3' "$out/home-files/.config/pg-go-mutate-tui/config.json"
              '';

            # Hermetic eval check for home/pn/default.nix's telemetry options
            # (ADR 0028, beads pg2-kqrrs.6 and pg2-arayh). The tool is always
            # built to emit; whether it does is the RUNTIME `enabled` key. Proves,
            # with repo-base's overlays.default applied (the consuming machine
            # repo's job):
            #   * `lib.getExe pkgs.pg-nix-log-wrapped` resolves (the wrapperPath
            #     default) and is rendered into ~/.config/pn/telemetry.toml;
            #   * the wrapper is in home.packages and telemetry.toml is written
            #     whether telemetry.enable is true OR false (no install gate);
            #   * `enabled` mirrors telemetry.enable (true / false);
            #   * spool_dir is rendered only when set;
            #   * the removed endpoint option fails evaluation with a message
            #     naming spool_dir.
            # Same narrow-stub shape as pg-go-mutate-tui-config-rendered above.
            # TEMPORARY STUB: until Phase 3 (pg2-kqrrs.7) adds
            # pg-nix-log-wrapped to overlays.default, a placeholder
            # pg-nix-log-wrapped is overlaid here; once the real overlay entry
            # exists `withDefault ? pg-nix-log-wrapped` is true and the stub is
            # never used (delete the stub then).
            pn-telemetry-hm-options =
              let
                withDefault = pkgs.extend self.overlays.default;
                stubWrapperOverlay = final: _prev: {
                  pg-nix-log-wrapped = final.writeShellScriptBin "pg-nix-log-wrapped" "exit 0";
                };
                pkgsWithOverlay =
                  if withDefault ? pg-nix-log-wrapped then withDefault else withDefault.extend stubWrapperOverlay;
                pnStub = pkgs.writeShellScriptBin "pn" "exit 0";

                mkEval =
                  evalPkgs: tcfg:
                  pkgs.lib.evalModules {
                    specialArgs = {
                      pkgs = evalPkgs;
                    };
                    modules = [
                      {
                        options.home = {
                          file = pkgs.lib.mkOption {
                            type = pkgs.lib.types.attrsOf (
                              pkgs.lib.types.submodule {
                                options.source = pkgs.lib.mkOption { type = pkgs.lib.types.path; };
                              }
                            );
                            default = { };
                          };
                          packages = pkgs.lib.mkOption {
                            type = pkgs.lib.types.listOf pkgs.lib.types.package;
                            default = [ ];
                          };
                          # pg2-s2xgyu: home/pn/default.nix defines
                          # home.activation.pnWorkspaceTomlWarn (3946872), so
                          # this narrow stub MUST declare the option or eval
                          # (and pre-land-eval) fails. Regression guard: this
                          # check itself.
                          activation = pkgs.lib.mkOption {
                            type = pkgs.lib.types.attrsOf pkgs.lib.types.anything;
                            default = { };
                          };
                        };
                        options.warnings = pkgs.lib.mkOption {
                          type = pkgs.lib.types.listOf pkgs.lib.types.str;
                          default = [ ];
                        };
                      }
                      {
                        # mkRemovedOptionModule reports through assertions.
                        options.assertions = pkgs.lib.mkOption {
                          type = pkgs.lib.types.listOf pkgs.lib.types.unspecified;
                          default = [ ];
                        };
                      }
                      ./home/pn/default.nix
                      {
                        config.phillipgreenii.programs.pn = {
                          enable = true;
                          package = pnStub;
                          telemetry = tcfg;
                        };
                      }
                    ];
                  };

                pkgNames = e: map pkgs.lib.getName e.config.home.packages;
                wrapperExe = pkgs.lib.getExe pkgsWithOverlay.pg-nix-log-wrapped;

                on = mkEval pkgsWithOverlay {
                  enable = true;
                  spool_dir = "/tmp/custom-spool";
                };
                noSpoolDir = mkEval pkgsWithOverlay { enable = true; };
                removedEndpoint = mkEval pkgsWithOverlay {
                  enable = true;
                  endpoint = "http://127.0.0.1:4318";
                };
                failedMsgs = e: map (a: a.message) (pkgs.lib.filter (a: !a.assertion) e.config.assertions);
                # Off is a RUNTIME state: the wrapper is still installed and the
                # file is still written, with enabled = false.
                off = mkEval pkgsWithOverlay { enable = false; };
                defaults = mkEval pkgsWithOverlay { };
                tomlOf = e: e.config.home.file.".config/pn/telemetry.toml".source;
                tomlSource = tomlOf on;
                noSpoolDirToml = tomlOf noSpoolDir;
                offToml = tomlOf off;
                defaultsToml = tomlOf defaults;
              in
              if on.config.phillipgreenii.programs.pn.telemetry.wrapperPath != wrapperExe then
                throw "pn telemetry wrapperPath default is not lib.getExe pkgs.pg-nix-log-wrapped"
              else if !(pkgs.lib.elem "pg-nix-log-wrapped" (pkgNames on)) then
                throw "telemetry.enable = true did not add pg-nix-log-wrapped to home.packages"
              else if !(pkgs.lib.elem "pg-nix-log-wrapped" (pkgNames off)) then
                throw "telemetry.enable = false must still install pg-nix-log-wrapped (always built to emit)"
              else if !(pkgs.lib.elem "pg-nix-log-wrapped" (pkgNames defaults)) then
                throw "default telemetry options must still install pg-nix-log-wrapped"
              else if pkgs.lib.elem "pg-nix-shim" (pkgNames defaults) then
                throw "phillipgreenii.programs.pn must NOT install pg-nix-shim unconditionally"
              else if !(pkgs.lib.elem "pg-reconcile-repo" (pkgNames defaults)) then
                throw "phillipgreenii.programs.pn must install pg-reconcile-repo (reconcile-repo skill step 4)"
              else if
                on.config.warnings != [ ]
                || noSpoolDir.config.warnings != [ ]
                || failedMsgs on != [ ]
                || failedMsgs noSpoolDir != [ ]
              then
                throw "telemetry must not warn or fail an assertion when the removed endpoint is unset"
              else if
                !(builtins.any (
                  m: pkgs.lib.hasInfix "telemetry.endpoint was removed" m && pkgs.lib.hasInfix "spool_dir" m
                ) (failedMsgs removedEndpoint))
              then
                throw "setting the removed telemetry.endpoint must fail an assertion naming spool_dir"
              else if !(off.config.home.file ? ".config/pn/telemetry.toml") then
                throw "telemetry.enable = false must still render ~/.config/pn/telemetry.toml (runtime switch)"
              else
                pkgs.runCommand "pn-telemetry-hm-options"
                  {
                    inherit
                      tomlSource
                      noSpoolDirToml
                      offToml
                      defaultsToml
                      wrapperExe
                      ;
                  }
                  ''
                    cat "$tomlSource"
                    grep -qxF 'enabled = true' "$tomlSource"
                    grep -qxF 'spool_dir = "/tmp/custom-spool"' "$tomlSource"
                    grep -qxF "wrapper_path = \"$wrapperExe\"" "$tomlSource"
                    echo --- off
                    cat "$offToml"
                    grep -qxF 'enabled = false' "$offToml"
                    grep -qxF "wrapper_path = \"$wrapperExe\"" "$offToml"
                    echo --- defaults
                    cat "$defaultsToml"
                    grep -qxF 'enabled = false' "$defaultsToml"
                    echo ---
                    cat "$noSpoolDirToml"
                    grep -qxF 'enabled = true' "$noSpoolDirToml"
                    if grep -q '^spool_dir' "$noSpoolDirToml"; then
                      echo "null spool_dir must not write a spool_dir key" >&2
                      exit 1
                    fi
                    grep -qxF "wrapper_path = \"$wrapperExe\"" "$noSpoolDirToml"
                    touch "$out"
                  '';

            # Eval-level check: the Light capability framework (Plan 5) behaves —
            # feature/isHuman gating, development subscription, bundle veto, and the
            # account-property typo→error guarantee.
            capability-framework-eval =
              let
                r = import ./tests/capability-framework.nix { inherit (pkgs) lib; };
                failures = builtins.attrNames (
                  pkgs.lib.filterAttrs (_: v: v == false) (removeAttrs r [ "allPass" ])
                );
              in
              pkgs.runCommand "capability-framework-eval" { } (
                if r.allPass then
                  "touch $out"
                else
                  throw "capability-framework assertions failed: ${toString failures}"
              );

            # Eval + run check: phillipgreenii.programs.pn.enable emits an activation WARNING
            # (stderr, exit 0) when PN_WORKSPACE_ROOT lacks pn-workspace.toml, stays
            # silent when the file is there or the variable is unset (activation cannot
            # tell where the workspace is), is absent entirely when pn is disabled, and
            # never writes the toml via home.file. Runs the real script in tmp dirs.
            pn-workspace-toml-warning =
              let
                r = import ./tests/pn-workspace-toml-warning.nix { inherit pkgs; };
              in
              pkgs.runCommand "pn-workspace-toml-warning" { } (
                if r.onWritesToml || r.offHasActivation then
                  throw "pn-workspace-toml-warning: toml written via home.file, or activation present when pn disabled"
                else
                  ''
                    set -eu
                    script=${pkgs.writeText "pn-warn.sh" r.data}
                    run() { env -i PATH="${pkgs.coreutils}/bin" "$@" ${pkgs.bash}/bin/bash -eu -o pipefail "$script"; }
                    absent=$(mktemp -d); present=$(mktemp -d); touch "$present/pn-workspace.toml"
                    # PN_WORKSPACE_ROOT lacking the toml: warning on stderr, exit 0
                    err=$(cd "$absent" && run PN_WORKSPACE_ROOT="$absent" 2>&1 >/dev/null)
                    case "$err" in *"pn-workspace.toml was not found"*) ;; *) echo "FAIL: no warning when absent: $err"; exit 1;; esac
                    # PN_WORKSPACE_ROOT at an empty dir overrides a present cwd toml: warning
                    err=$(cd "$present" && run PN_WORKSPACE_ROOT="$absent" 2>&1 >/dev/null)
                    case "$err" in *"was not found"*) ;; *) echo "FAIL: env-root absent not warned: $err"; exit 1;; esac
                    # present via PN_WORKSPACE_ROOT: silent
                    err=$(cd "$absent" && run PN_WORKSPACE_ROOT="$present" 2>&1)
                    [ -z "$err" ] || { echo "FAIL: warned with env root present: $err"; exit 1; }
                    # systemd activation: no PN_WORKSPACE_ROOT, CWD is the home
                    # directory, workspace in a subdirectory: silent
                    home=$(mktemp -d); mkdir "$home/workspace"; touch "$home/workspace/pn-workspace.toml"
                    err=$(cd "$home" && run HOME="$home" 2>&1)
                    [ -z "$err" ] || { echo "FAIL: warned for workspace below home: $err"; exit 1; }
                    # same, with the variable set but empty: silent
                    err=$(cd "$home" && run HOME="$home" PN_WORKSPACE_ROOT= 2>&1)
                    [ -z "$err" ] || { echo "FAIL: warned with empty env root: $err"; exit 1; }
                    # no variable and no toml anywhere: cannot tell, silent
                    err=$(cd "$absent" && run 2>&1)
                    [ -z "$err" ] || { echo "FAIL: warned without a known root: $err"; exit 1; }
                    touch $out
                  ''
              );

            # Eval + run check: the pn store.toml is installed when ONLY devbox or
            # ONLY flox is set (install-condition regression guard), renders both
            # keys, and is absent when nothing is set. The generated file is read
            # inside runCommand (no import from derivation).
            pn-store-toml-toggles =
              let
                r = import ./tests/pn-store-toml-toggles.nix { inherit pkgs; };
              in
              pkgs.runCommand "pn-store-toml-toggles" { } (
                if !r.floxInstalled || !r.devboxInstalled || r.noneInstalled then
                  throw "pn-store-toml-toggles: install condition wrong (flox=${lib.boolToString r.floxInstalled} devbox=${lib.boolToString r.devboxInstalled} none=${lib.boolToString r.noneInstalled})"
                else
                  ''
                    set -eu
                    grep -x 'flox = true' ${r.floxSource}
                    grep -x 'devbox = false' ${r.floxSource}
                    grep -x 'devbox = true' ${r.devboxSource}
                    grep -x 'flox = false' ${r.devboxSource}
                    touch $out
                  ''
              );

            # Eval + run check: the pn rebuild.toml (disk-headroom guard) is always
            # installed with the documented defaults, mode = "warn" renders warn,
            # and an invalid mode fails evaluation. The generated file is read
            # inside runCommand (no import from derivation).
            pn-rebuild-toml =
              let
                r = import ./tests/pn-rebuild-toml.nix { inherit pkgs; };
              in
              pkgs.runCommand "pn-rebuild-toml" { } (
                if !r.bogusFails then
                  throw "pn-rebuild-toml: mode = \"bogus\" must fail evaluation"
                else
                  ''
                    set -eu
                    grep -x 'mode = "warn"' ${r.defaultSource}
                    grep -x 'floor_gb = 12' ${r.defaultSource}
                    grep -x 'growth_allowance_gb = 22' ${r.defaultSource}
                    grep -x 'max_growth_allowance_gb = 28' ${r.defaultSource}
                    grep -x 'remedy = "pn store audit"' ${r.defaultSource}
                    grep -x 'mode = "off"' ${r.offSource}
                    touch $out
                  ''
              );

            # Evaluates every moved tool module alone and checks its per-leaf legacy
            # option aliases (see tests/legacy-option-aliases.nix for the cases).
            legacy-option-aliases =
              let
                pkgsO = pkgs.extend self.overlays.default;
                r = import ./tests/legacy-option-aliases.nix {
                  inherit (pkgs) lib;
                  pkgs = pkgsO;
                };
              in
              if r.failures != [ ] then
                throw "legacy-option-aliases failed:\n${pkgs.lib.concatMapStringsSep "\n" (m: "- ${m}") r.failures}"
              else
                pkgs.runCommand "legacy-option-aliases" { } "touch $out";

            # The old option paths of the moved tool modules may appear only in the
            # alias helper, its tests and the historical docs (ADRs, superpowers
            # specs and plans). Anything else would be a stale reference.
            legacy-option-paths-confined =
              pkgs.runCommand "legacy-option-paths-confined" { nativeBuildInputs = [ pkgs.ripgrep ]; }
                ''
                  cd ${self}
                  tools='pn|pg-hooks|pg-go-mutate-tui|pg-go-mutate|pg-test-runner|gogate|pjira|pg-tempo-search|pg-nix-shim'
                  hits=$(rg -n --hidden -g '!.git' \
                    -g '!lib/legacy-alias.nix' \
                    -g '!tests/legacy-option-aliases.nix' \
                    -g '!docs/adr/**' \
                    -g '!docs/superpowers/**' \
                    -e "phillipgreenii\\.($tools)\\b" \
                    -e "\"phillipgreenii\" +\"($tools)\"" . || true)
                  if [ -n "$hits" ]; then
                    echo "old option paths outside the allowlist:" >&2
                    echo "$hits" >&2
                    exit 1
                  fi
                  touch $out
                '';

            # Eval-level check (bead pg2-y1z3fk): the flox overlay's default
            # (floxPkgs = flox's own cacheable packages output) and its opt-in
            # fallback (floxPkgsNoChecks = the doCheck = false chain) are both
            # wired as documented in flake-modules/overlays/flox.nix. Stubbed flox
            # input; no flox source, build or network.
            flox-overlay-eval =
              let
                r = import ./tests/flox-overlay.nix { inherit pkgs; };
                failures = builtins.attrNames (pkgs.lib.filterAttrs (_: v: v != true) r);
              in
              pkgs.runCommand "flox-overlay-eval" { } (
                if failures == [ ] then
                  "touch $out"
                else
                  throw "flox-overlay assertions failed: ${toString failures}"
              );

            # Eval-time check: fixture files exist and lock declares all heavy inputs.
            consumer-fixture-eval =
              pkgs.runCommand "consumer-fixture-eval"
                {
                  nativeBuildInputs = [ pkgs.jq ];
                }
                ''
                  set -euo pipefail
                  test -f ${./tests/consumer-fixture}/flake.nix
                  test -f ${./tests/consumer-fixture}/flake.lock
                  ${pkgs.jq}/bin/jq -e '.nodes | has("nixpkgs-unstable")' ${./tests/consumer-fixture}/flake.lock >/dev/null
                  ${pkgs.jq}/bin/jq -e '.nodes | has("llm-agents")' ${./tests/consumer-fixture}/flake.lock >/dev/null
                  ${pkgs.jq}/bin/jq -e '.nodes | has("flox")' ${./tests/consumer-fixture}/flake.lock >/dev/null
                  ${pkgs.jq}/bin/jq -e '.nodes | has("nix-vscode-extensions")' ${./tests/consumer-fixture}/flake.lock >/dev/null
                  touch $out
                '';

            # Bead pg2-jcqar acceptance criterion 4: this repo's own
            # repo-specific pg-test-runner config (pgTestRunnerRepoConfig,
            # above) MUST keep pg-test-runner from misclassifying/choking on
            # lib/bash-builders-tests/ -- the mkBashBuilders framework's own
            # bats-suite fixtures, which exist to be driven by that
            # directory's own check derivations, never run standalone. A
            # synthetic fixture tree (not the real repo) proves the ignore
            # entry is DECISIVE, differentially: the SAME binary, run with
            # vs. without the repo config, discovers lib/bash-builders-tests
            # only in the without-repo-config case, while a real project
            # (realproj) is discovered either way.
            pg-test-runner-repo-config-ignores-bash-builders-tests =
              let
                ptr = pgTestRunnerScripts.pg-test-runner.script;
                fixtureGoMod = pkgs.writeText "pg-test-runner-fixture-go.mod" ''
                  module example.com/realproj

                  go 1.21
                '';
                fixtureBats = pkgs.writeText "pg-test-runner-fixture-sample.bats" ''
                  #!/usr/bin/env bats
                  @test "framework fixture" { true; }
                '';
              in
              pkgs.runCommand "check-pg-test-runner-repo-config-ignores-bash-builders-tests"
                {
                  nativeBuildInputs = [
                    pkgs.git
                    pkgs.go
                  ];
                }
                ''
                  set -euo pipefail
                  root="$TMPDIR/fixture"
                  mkdir -p "$root"
                  cd "$root"
                  git init -q .

                  mkdir -p realproj
                  cp ${fixtureGoMod} realproj/go.mod

                  mkdir -p lib/bash-builders-tests/sample-cmd/tests
                  cp ${fixtureBats} lib/bash-builders-tests/sample-cmd/tests/test-sample-cmd.bats

                  with_repo_config="$("${ptr}/bin/pg-test-runner" --config ${pgTestRunnerRepoConfigJson} --all 2>&1)" || true
                  echo "-- with repo config --"
                  echo "$with_repo_config"
                  echo "$with_repo_config" | grep -q 'realproj' || {
                    echo "FAIL: repo config's --all did not discover the real project" >&2
                    exit 1
                  }
                  if echo "$with_repo_config" | grep -q 'bash-builders-tests'; then
                    echo "FAIL: repo config's --all still discovered lib/bash-builders-tests/ (ignore entry not effective)" >&2
                    exit 1
                  fi

                  with_default_config="$("${ptr}/bin/pg-test-runner" --all 2>&1)" || true
                  echo "-- with bare default config (no repo override) --"
                  echo "$with_default_config"
                  echo "$with_default_config" | grep -q 'bash-builders-tests' || {
                    echo "FAIL: expected the bare default config to still discover lib/bash-builders-tests/, proving the repo config's ignore entry -- not fixture structure -- is what excludes it" >&2
                    exit 1
                  }

                  touch $out
                '';

            # The rendered pg-test-runner config keeps the 300s default and pins the
            # EXACT projectTimeouts map (empty: no project carries a larger cap), so
            # re-raising any per-project cap is a visible diff in this check. A cap
            # may only come back with a documented measurement in config.nix.
            pg-test-runner-config-project-timeouts =
              pkgs.runCommand "check-pg-test-runner-config-project-timeouts"
                {
                  nativeBuildInputs = [ pkgs.jq ];
                }
                ''
                  set -euo pipefail
                  cfg=${pgTestRunnerRepoConfigJson}
                  jq -e '.timeoutSeconds == 300' "$cfg" >/dev/null || {
                    echo "FAIL: default timeoutSeconds is not 300" >&2
                    exit 1
                  }
                  jq -e '.projectTimeouts == {}' "$cfg" >/dev/null || {
                    echo "FAIL: projectTimeouts is not the pinned empty map; got:" >&2
                    jq -c '.projectTimeouts' "$cfg" >&2
                    exit 1
                  }
                  touch $out
                '';

            # Cross-check `pgm_pkg_hash` (modules/pg-go-mutate/lib/pg-go-mutate-lib.bash) against
            # the Go pkghash.Compute implementation (pg-go-mutate-tui/internal/pkghash) on the same
            # fixture. Originally a bats test inside pg-go-mutate-lib's OWN check
            # (modules/pg-go-mutate/lib/tests/test-pg-go-mutate-lib.bats, added by pg2-vsrkc), but
            # that check packages pg-go-mutate-lib as a Pattern-A mkBashLibrary (`src = ./.;`), so
            # the sibling pg-go-mutate-tui directory the test needed to `cd` into never existed in
            # that check's sandbox -- deterministic "No such file or directory" (bead pg2-nwtf2).
            # mkBashLibrary has no Pattern-B/modRoot equivalent of mkGoApp/mkGoBinary's fileset-union
            # src (lib/bash-builders.nix hardcodes `sourceFile = src + "/${name}.bash"`), so rather
            # than invent framework surface just for this one cross-check, it moved HERE: a
            # top-level check where both the composed bash lib and the tui module's Go source are
            # ordinary nix paths in the SAME derivation. `hashprint` needs no third-party Go module
            # (internal/pkghash imports only stdlib), so `go run` needs no network in the sandbox.
            pg-go-mutate-lib-pkghash-cross-check =
              let
                tuiModuleDir = ./modules/pg-go-mutate/pg-go-mutate-tui;
                fixtureDir = tuiModuleDir + "/internal/pkghash/testdata/fixture";
              in
              pkgs.runCommand "check-pg-go-mutate-lib-pkghash-cross-check"
                {
                  nativeBuildInputs = [ pkgs.go ];
                }
                ''
                  set -euo pipefail
                  # HOME is read-only in the nix sandbox; go needs a writable build
                  # cache (mirrors setup() in test-pg-go-mutate-lib.bats).
                  export HOME="$TMPDIR" GOCACHE="$TMPDIR/go-build"
                  export XDG_STATE_HOME="$TMPDIR/state"
                  go telemetry off >/dev/null 2>&1 || true

                  # shellcheck disable=SC1091
                  source ${pgGoMutateScripts.pg-go-mutate-lib.lib}

                  bash_hash="$(pgm_pkg_hash ${fixtureDir})"
                  go_hash="$(cd ${tuiModuleDir} && go run ./internal/pkghash/cmd/hashprint ${fixtureDir})"

                  if [ -z "$bash_hash" ]; then
                    echo "FAIL: pgm_pkg_hash produced empty output" >&2
                    exit 1
                  fi
                  if [ "$bash_hash" != "$go_hash" ]; then
                    echo "FAIL: bash pgm_pkg_hash ($bash_hash) != Go pkghash.Compute ($go_hash)" >&2
                    exit 1
                  fi
                  touch $out
                '';
          }
          // ulScripts.checks
          // pnwfScripts.checks
          // pgGoMutateScripts.checks
          // pgTestRunnerScripts.checks
          // pgHooksScripts.checks
          // gogateScripts.checks
          // pgTempoSearchScripts.checks
          // pgGitCheckIdentityScripts.checks
          // pgReconcileRepoScripts.checks
          // pgCheckGrafanaAlertUidsScripts.checks
          // lintGrafanaDashboardsScripts.checks
          # Light the foundational bash-builder contract suite (18 bats + module-shape
          # assertion across mkBashLibrary/mkBashScript/mkBashModule). Was dead code —
          # never imported by any .nix (bead pg2-fqar3 / prior deep-dive T1).
          // (import ./lib/bash-builders-tests { inherit bashBuilders pkgs; }).checks
          // (import ./tests/alert-contract/checks.nix {
            inherit pkgs lib self;
            tool = self.packages.${system}.alert-contract-check;
          });
        };

      flake = {
        flakeModules = {
          treefmt = import ./flake-modules/treefmt.nix inputs;
          pre-commit = import ./flake-modules/pre-commit.nix inputs;
          devshell = ./flake-modules/devshell.nix;
          checks = ./flake-modules/checks.nix;
          alert-contract = ./flake-modules/alert-contract.nix;
          alert-host-sleep = ./flake-modules/alert-host-sleep.nix;
          gomod2nix-overlay = import ./flake-modules/overlays/gomod2nix.nix inputs;
          unstable-overlay = ./flake-modules/overlays/unstable.nix;
          cmux-overlay = ./flake-modules/overlays/cmux.nix;
          llm-agents-overlay = ./flake-modules/overlays/llm-agents.nix;
          vscode-extensions-overlay = ./flake-modules/overlays/vscode-extensions.nix;
          flox-overlay = ./flake-modules/overlays/flox.nix;
        };

        homeModules = {
          pn = import ./home/pn/default.nix;
          pjira = import ./home/pjira/default.nix;
          pg-go-mutate = import ./home/pg-go-mutate/default.nix;
          pg-go-mutate-tui = import ./home/pg-go-mutate-tui/default.nix;
          pg-test-runner = import ./home/pg-test-runner/default.nix;
          pg-hooks = import ./home/pg-hooks/default.nix;
          gogate = import ./home/gogate/default.nix;
          pg-tempo-search = import ./home/pg-tempo-search/default.nix;
          install-metadata = ./home-modules/install-metadata.nix;
          # Light capability model framework (Plan 5): declares the shared
          # phillipgreenii.account.* property namespace + phillipgreenii.bundles.*
          # aggregation options. Installs nothing; capability DEFINITIONS live in
          # the consuming flakes. Import alongside those capability modules.
          # Exported as a PATH (not `import`ed) so the module system keys it by path
          # and DEDUPES when both nix-personal (accounts resolver threads it) and
          # nix-agent-support (homeModules.capabilities imports it) pull it into the
          # same home-manager eval — otherwise the shared account.* options are
          # declared twice ("already declared"). Mirrors install-metadata above.
          capability-framework = ./home/capability-framework/default.nix;
          # pg-nix-shim: nix and darwin-rebuild shim on the user PATH. A PATH, not
          # an import, for the same dedupe reason as capability-framework above.
          pg-nix-shim = ./home/pg-nix-shim/default.nix;
        };
        # repo-base's first darwin module set, exported as the aggregate
        # darwinModules.default (mirrors agent-support). Currently carries the pn
        # module, which registers phillipgreenii.observability.logSources.pn so pn's
        # JSONL event stream is collected into Loki (pull/filelog). Inert until a
        # machine flake imports it; see darwin/default.nix and darwin/modules/pn.
        darwinModules = {
          default = ./darwin;
          # Alert contract option modules, exported as PATHS so the module system dedupes them.
          alert-contract-options = ./darwin/alert-contract/options.nix;
          alert-contract-option-stubs = ./darwin/alert-contract/stubs.nix;
        };

        # Single default overlay for this flake's own packages. Surfaces the pn
        # workspace tool as pkgs.pn so consumers (and homeModules.pn) consume it
        # like any other package via mkPackageOption, instead of injecting it
        # through _module.args. Mirrors overlays.default in the overlay /
        # support-apps flakes. Add future base packages here.
        overlays.default = final: _prev: {
          inherit (self.packages.${final.stdenv.hostPlatform.system})
            pn
            pn-workspace-toml-enforce
            pjira
            pg-nix-log-wrapped
            pg-nix-shim
            pg-go-mutate
            pg-go-mutate-tui
            pg-test-runner
            pg-hooks
            pre-commit-fix
            pre-land-eval
            gogate
            pg-tempo-search
            pg-git-check-identity
            pg-reconcile-repo
            ;
        };

        lib =
          # Version helpers
          (import ./lib/version.nix)
          # The JSON config of `alert-contract-check sleep`, built from the options of
          # flakeModules.alert-host-sleep (also used by the module's tests).
          // {
            mkAlertHostSleepConfig = import ./flake-modules/alert-host-sleep-config.nix;
          }
          # Bash builders framework + package helpers
          // {
            inherit ((import ./nix/packages.nix { }))
              mkBashBuilders
              mkGoBuilders
              mkManPage
              mkClaudeMarketplaceBuilders
              ;
          }
          # Python package builder factory (lock-driven via uv2nix, ADR 0022;
          # per-source digest versioning retained, ADR 0011). The uv2nix ecosystem
          # inputs are curried in HERE — the loader is per-package (needs each
          # package's src) so it cannot be a global pkgs overlay like gomod2nix;
          # the exported factory keeps its `{ pkgs; lib; mkSrcDigest; }` signature.
          // {
            mkPythonBuilders = import ./lib/python-package.nix {
              inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
            };
          }
          # Opt-in golangci-lint pre-commit hook for extraHooks (docs/hooks.md,
          # "Linters run at pre-commit"): new findings only, touched Go modules
          # only, no nix at hook time (HK-2), skips inside the nix sandbox.
          // {
            # Pinned-Python drift guard: mkNoPinnedPythonCheck pkgs { src; allowlist?; name? } -> checks attribute.
            mkNoPinnedPythonCheck = pkgs: (import ./lib/no-pinned-python.nix { inherit pkgs; }).mkCheck;
          }
          // {
            mkGolangciHook = args: import ./nix/golangci-hook.nix args;
          }
          # Opt-in pg-go-vet pre-commit / pre-land hook, the sibling of
          # mkGolangciHook: whole-module scrapepath rule in each touched Go
          # module, no nix at hook time (HK-2), skips inside the nix sandbox.
          // {
            mkPgGoVetHook = args: import ./nix/pg-go-vet-hook.nix args;
          }
          # Shared launchd Background-band rule (nix-personal ADR 0063).
          // {
            launchdBackgroundBand = import ./lib/launchd-background-band.nix;
          }
          # Activation-script output helpers
          // (import ./lib/activation.nix { })
          # Capability-authoring helpers for the Light capability model (Plan 5):
          # mkCapability / mkBundle / enableFeatureIf.
          // (import ./lib/capabilities.nix { lib = inputs.nixpkgs.lib; })
          # The ONE list of allowed Grafana folder titles (ADR 0040): consumed by the
          # check-grafana-alert-uids hook here and by nix-support-apps' folders.nix.
          // (
            let
              grafanaFoldersFile = ./modules/pg-check-grafana-alert-uids/pg-check-grafana-alert-uids/grafana-folders.txt;
            in
            {
              inherit grafanaFoldersFile;
              grafanaFolders = inputs.nixpkgs.lib.filter (t: t != "") (
                inputs.nixpkgs.lib.splitString "\n" (builtins.readFile grafanaFoldersFile)
              );
            }
          );
      };
    };
}
