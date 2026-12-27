# phillipg-nix-repo-base — Repository Rules

Shared Nix infrastructure (builders, `pn` workspace tooling, lib helpers) imported by the other
`nix-*` flakes in this workspace.

## Beads Labels

Every bead filed against this repo MUST carry the repo label `base`.

If the bead concerns one specific project, it MUST also carry that project's label — the basename
of the relevant directory. Two kinds of project roots exist here:

- **Container roots** `home/` and `modules/`: each immediate subdirectory is one project (e.g.
  `modules/pn` → `pn`, `home/pg-go-mutate` → `pg-go-mutate`).
- **Standalone plugin directories** `pn-workspace-rules/` and `capability-model/`: each is itself
  one project. Whatever internal structure either has (e.g. `skills/`, `commands/`, `agents/`,
  `.claude-plugin/`) is plugin plumbing, not a separate project.

Run `ls home modules` for the current valid set of container-root projects: that directory listing
IS the source of truth, not an enumerated table here, so it cannot go stale as projects are added,
removed, or renamed.

A bead about repo-wide or cross-cutting concerns (flake-level, CI, docs shared across projects,
`lib/` helpers used by everything) MUST carry only the repo label, no project label.

**Known exceptions**: the same project is named differently depending on which root you look
under, so the path rule cannot resolve one canonical label from the directory name alone.
`pg2-isnmv` audited the full `home/`/`modules/` layout end-to-end (2026-08-19) and confirmed these
are the only two instances. Operator ruling 2026-08-19: leave the directory names as-is — these
are deliberate, permanent aliases, not a pending rename. Either name is acceptable:

- `pjira` or `jira` (`home/pjira` vs `modules/jira`)
- `capability-framework` or `capability-model` (`home/capability-framework` vs top-level
  `capability-model/`)

No other cross-root splits were found: `pg-go-mutate` and `pn` are spelled identically under both
`home/` and `modules/`; `modules/pnwf` and `modules/ul` have no `home/` counterpart to conflict
with (`pnwf`'s home-manager module lives in the `phillipgreenii-nix-agent-support` repo, not here);
and `pn-workspace-rules/` is a distinct project from `pn`/`pnwf`, not an alias of either.

## Architecture Decision Records

ADRs live in `docs/adr/` (`index.md` lists them). Read relevant ADRs before changing the area they
cover; see `docs/adr/0000-use-architecture-decision-records.md` for the process.

## Grafana alert severity

Every Grafana alert rule defined in a workspace repo MUST carry a `severity` label that is one of
`critical`, `error`, `warning`, `info`, and daemon "not running" alerts default to `error` with a
per-daemon override. The standard (levels, delivery, daemon default and override) is the convention
page [`docs/alert-severity.md`](docs/alert-severity.md), decided in ADR
[0035](docs/adr/0035-grafana-alert-severity-standard.md). It does not cover the desk tool's
attention severities.

## Alert rules and host sleep (`alert-host-sleep`)

Every alert rule MUST carry a `sleep_class` annotation (`staleness`, `rate`, `persistent` or
`event`) and the gate or bridge that class needs, because the host sleeps and Prometheus scrapes
nothing while it does. A `persistent` rule MUST NOT have an awake gate; a waiver is only for the
closed kinds `deadline` and `self-liveness`. The convention (classes, shape table, accepted forms,
sizing, rejected forms, test obligations) is the page
[`docs/alert-host-sleep.md`](docs/alert-host-sleep.md), decided in ADR
[0047](docs/adr/0047-alert-rules-declare-a-host-sleep-class.md) (Proposed).

## Alert rules, runbooks and inhibition

Every alert rule an app defines MUST follow the rule contract (Prometheus or Loki rule files with
`rule_uid`, `runbook_id`, optional `inhibited_by`), carry a runbook, and pass the contract checks.
The convention is the page [`docs/alert-runbooks.md`](docs/alert-runbooks.md), decided in ADR
[0046](docs/adr/0046-alert-rules-as-prometheus-files-with-runbooks-and-inhibition.md). The
`severity` vocabulary stays the one in `docs/alert-severity.md`.

## SwiftBar title width (`swiftbar-title-width`)

Every SwiftBar menu-bar plugin in the workspace repos MUST offer a wide and a narrow (notch-safe,
ideally one colour-coded glyph) title, switched by a dropdown Title row and persisted in a state
file, and its title MUST show only the primary state. The convention (contract, setting file and
flag, refresh rate, test checklist, open decisions) is the page
[`docs/swiftbar-title-width.md`](docs/swiftbar-title-width.md), decided in ADR
[0036](docs/adr/0036-swiftbar-plugins-offer-wide-and-narrow-titles.md). A third setting value `auto`
follows the primary display by reading the machine-wide class file
(`<state base>/display-class/class`, written only by the display-class helper); it is decided in ADR
[0039](docs/adr/0039-swiftbar-title-width-auto.md) and the Title row cycles wide, narrow, auto.

## Go packages (`mkGoApp` / `mkGoBinary`)

Go apps built through the `mkGoApp` / `mkGoBinary` helpers (`lib/go-builders.nix`) use the
**gomod2nix engine** (`buildGoApplication`). Authority: **ADR
[0008](docs/adr/0008-adopt-gomod2nix-for-go-packages.md)** (supersedes 0007; retains 0006
per-source-digest versioning).

Rules for this family:

- Pass **`gomod2nixToml = ./gomod2nix.toml;`** (required). Do **not** use `vendorHash`,
  `localReplaceModules`, or `buildGoModule` for these packages.
- Commit a **`gomod2nix.toml`** beside each package's `go.mod`. It must be git-tracked — an
  untracked toml is invisible to flake builds (and to `pn workspace apply`).
- Bump dependencies with **`go mod tidy && nix run github:nix-community/gomod2nix/<locked rev> -- generate --with-deps`**
  (not `nix-update`, no `vendorHash` dance; `<locked rev>` is the `gomod2nix` rev in `flake.lock`).
  `--with-deps` is REQUIRED: it writes the `cachePackages` list that primes the Go build cache, and a
  plain `generate` silently removes it (ADR [0031](docs/adr/0031-go-build-cache-decoupled-from-src.md)).
  Regenerate + commit the toml when deps change; pure first-party edits (incl. a local-replace
  sibling) need no regeneration.
- **Pattern A** — single module at the package root: `src = lib.cleanSource ./.;`, no `modRoot`.
- **Pattern B** — a local `replace => ../sibling` in `go.mod`: root the source at the parent so the
  sibling is in one store tree —
  `src = lib.fileset.toSource { root = ./..; fileset = lib.fileset.unions [ ./. ../sibling ]; };`
  plus `modRoot = "<name>";`. `mkGoApp` then sets `pwd = src + "/<name>"` and `buildGoApplication`
  resolves the replace natively via a symlink (no vendoring, no hash).
- **Package builds do not run tests.** `mkGoApp` / `mkGoBinary` default to `doCheck = false`
  (operator ruling 2026-10-01, bead pg2-pla9d.2; ADR
  [0037](docs/adr/0037-check-tiering-by-stage-package-builds-run-no-tests.md), which supersedes
  ADR 0021; the ADR 0008 amendment is the implementation record), overriding
  gomod2nix's default of `true`. A green package build is NOT a test result. Every Go module with
  tests MUST have its own `goBuilders.mkGoTest` check (`checks.<system>.<name>-go-tests`, e.g.
  `pn-go-tests`, `pg-go-mutate-tui-go-tests`). Pass `doCheck = true` only for a package that
  genuinely relies on its own check phase, and say why. `mkGoBinary`'s `testDeps` only matter
  with `doCheck = true`; tools the mkGoTest suite needs go on that check's `testDeps`.

Note: raw `buildGoModule` packages that do **not** go through these helpers (e.g. third-party
repackages) keep their own `vendorHash` — this guidance is scoped to the `mkGoApp`/`mkGoBinary`
family.

### Go daemons

A Go daemon that exposes the opt-in pprof endpoint follows the convention page
[`docs/go-daemons.md`](docs/go-daemons.md) (module requirements, shared package, daemon
requirements). Every Go daemon under launchd also MUST meet its "Shutdown requirements" section
(root context, bounded deadline, `ExitTimeOut`). Capturing and reading a profile, including the goroutine-dump warning, is the
[`docs/go-daemon-profiling-runbook.md`](docs/go-daemon-profiling-runbook.md) runbook.

## Go tests (`pg-test-runner` labels)

The test-kind label vocabulary and the `pg-test-runner` design (labels, selection semantics, exit
codes) are defined in full in the design spec:
`docs/superpowers/specs/2026-08-24-pg-test-runner-design.md` (section 1, section 2.4). This
section only states the Go-specific conventions; read the spec for the cross-language rules.

- **Labels**: non-unit kinds (`integration`, `smoke`, `contract`, and repo-specific tags such as
  the pre-existing `hostile`) carry a REGISTERED Go build tag on the test file. An untagged test
  file is `unit` by default — the Go idiom, since unit cannot be positively tagged without
  breaking the default build.
- **Unit-only**: `go test -race -run '^(Test|Example)' ./...` (the hooks set `PG_TEST_RUNNER_RACE=0`,
  so neither commit-time nor pre-land runs `-race`; agents run it during development). `Fuzz*` targets are excluded (the
  `-run` anchor never matches them), and `-fuzz` MUST NOT be passed for the unit tier — no
  seed-corpus replay in the commit-time run.
- **All tests**: `go test -tags {allLabels} ./...`, where `{allLabels}` is every registered
  `nonUnitLabels` entry comma-joined (currently `integration,smoke,contract,hostile`). Go's
  `-tags` is a SUPERSET, not a filter — tagged files ADD to the default build rather than
  replacing it, so "all" really means "unit plus every tagged kind", never a plain
  `go test ./...`.
- **Not a label**: platform/GOOS build constraints (`//go:build darwin`, `_darwin_test.go`
  filenames) are a DIFFERENT axis from test-kind labels — a platform-gated test carrying no
  non-unit tag is still `unit`. Don't conflate the two.
- **Config surface**: the registered label set (`nonUnitLabels`) is defined by the nix option
  `phillipgreenii.programs.pg-test-runner.config` (default registry: `modules/pg-test-runner/config.nix`)
  and rendered to JSON via `pkgs.formats.json`. Registering a new non-unit label — or changing
  either command above — is a **configuration change**, never a `pg-test-runner` code change.
- **`-trimpath`-safe helpers**: a test helper MUST NOT derive a file path from `runtime.Caller`,
  `runtime.Callers`, `CallersFrames` or a frame's `File`, nor call `importer.Default()` without
  first setting `build.Default.GOROOT` from `go env GOROOT`: `-trimpath` rewrites recorded source
  paths and leaves the compiled-in GOROOT empty. Resolve files from the working directory (the
  package under test's directory), `//go:embed` them, or build by import path. The
  `trimpath-safe-go` pre-commit hook (`scripts/check-trimpath-safe-go.sh`, guard
  `tests/check-trimpath-safe-go.bats`) rejects those forms in every `.go` file unless the line ends
  with `// trimpath-ok: <reason>`.

## Python packages (`mkPythonPackage`)

Python apps built through `lib.mkPythonBuilders` → `mkPythonPackage` (`lib/python-package.nix`) use
the **uv2nix engine**: the shipped closure is resolved from each package's committed **`uv.lock`**, not
name-matched against nixpkgs. Authority: **ADR
[0022](docs/adr/0022-adopt-uv2nix-for-python-packages.md)** (retains 0006/0011 per-source-digest
versioning).

Rules for this family:

- Commit a **`uv.lock`** beside `pyproject.toml`. It is **load-bearing** — it drives the build closure,
  not just dev/CI — and must be git-tracked (an untracked lock is invisible to flake builds, and
  `loadWorkspace` requires one at the workspace root). Do **not** delete/gitignore it or exclude it
  from `src`.
- Refresh dependencies with **`uv lock`** (or `uv add`) and commit the lock. There is **no** generate
  step and **no** second lock artifact (unlike gomod2nix) — uv2nix reads `uv.lock` directly, so
  `update-locks.sh` needs no uv2nix-specific step.
- Do **not** hand-package deps via `fetchPypi` or add ad-hoc PyPI-name-to-nixpkgs mappings — the lock
  resolves everything, including deps absent from nixpkgs by name. (`mkPythonPackage`'s legacy
  `customDeps`/`pypiToNixNameMappings`/`allowMissingDeps`/`extraNativeBuildInputs` args were accepted
  no-ops under ADR 0022 during the support-apps cutover window; they have since been removed — bead
  `pg2-kawbn` — now that no consumer passes them.)
- The interpreter stays `pkgs.python3`; per-source-digest versioning (ADR 0006/0011) is preserved — the
  nvd-visible `version` (`0.0.0-<digest>`) is stamped on the wrapper and the runtime `--version`
  (`YY.MM.DD.SSSSS+<digest>`) is stamped on the root package's build.
- Fixture locks under `lib/fixtures/` are intentionally pinned — never `uv lock --upgrade` them.

## Python tests (`pg-test-runner` labels)

The test-kind label vocabulary and the `pg-test-runner` design (labels, selection semantics, exit
codes) are defined in full in the design spec:
`docs/superpowers/specs/2026-08-24-pg-test-runner-design.md` (section 1, section 2.4). This
section only states the Python-specific conventions; read the spec for the cross-language rules.

- **Labels**: the label IS which directory a test file lives in — `tests/unit/` is `unit`,
  `tests/<label>/` is that label — not a pytest marker or decorator applied to individual tests.
  `labelAliases` maps a label to a project's native directory name where it diverges from the
  standard vocabulary (e.g. `contract` → `contracts`, for a project's pre-existing
  `tests/contracts/`). Support directories (`factories/`, `helpers/`, `fixtures/`) are not kinds.
- **This was deliberate, not an oversight**: directory-over-markers is a considered decision —
  pytest markers were evaluated and rejected in favor of directory structure, so classification
  needs one mechanism (the directory a file lives in) and zero per-test marker migration.
- **Unit-only**: `uv run --frozen --offline pytest tests/unit` (probed first — vacuous, exit `0`,
  if `tests/unit` doesn't exist). Resolves from the committed `uv.lock`; `--offline` keeps the
  no-network rule, so a cold `uv` cache fails loud rather than silently reaching the network (fix:
  a manual `uv sync`).
- **All tests**: `uv run --frozen --offline pytest tests` (the shipped default — no path
  restriction, so every directory runs unfiltered). Selecting one non-unit label instead runs
  `pytest tests/<label>` (alias-mapped); a multi-label request repeats the invocation once per
  label rather than passing a single combined path, since there is no Go-style superset flag for
  Python.
- **Config surface**: the registered label set (`nonUnitLabels`) and `labelAliases` live under the
  nix option `phillipgreenii.programs.pg-test-runner.config` (default registry:
  `modules/pg-test-runner/config.nix`), rendered to JSON via `pkgs.formats.json`. Registering a new
  non-unit label, adding an alias, or changing either command above is a **configuration change**,
  never a `pg-test-runner` code change.

## Pre-commit hooks (per-clone hook bundle and `pg-hooks`)

The full reference (stages, `pg-hooks` commands, messages, exit codes, bundle layout and the
operator runbook) is [`docs/hooks.md`](docs/hooks.md); the design is
`docs/superpowers/specs/2026-10-01-per-clone-hook-bundle-design.md`. Summary:

- **Probe, do not guess.** Run `pg-hooks status`; its states, its `hooks=` key and the
  `pg-hooks.enabled` opt-out are defined in [`docs/hooks.md`](docs/hooks.md). Never probe with
  `test -f .pre-commit-config.yaml`: a repo with a bundle has no such file in its working tree yet
  its hooks are live. Exit `127` means `pg-hooks` is not installed; ask the operator to run
  `pn workspace apply`.
- **Before committing:** `git add <files>; pg-hooks fix; git commit` (`pre-commit-fix` is the same
  command). **Before landing:** `pg-hooks run pre-land`.
- **Nothing is written into a working tree** and a git hook MUST NOT invoke nix (HK-2). Agents MUST
  NOT write `core.hooksPath`. A rebuild of the bundle is a nix build: run it through `bgrun` and
  check it with `bgcheck`.
- **The bundle is the only hook mechanism** (ADR
  [0032](docs/adr/0032-per-clone-hook-bundle-replaces-generated-config-and-shim.md)).
  `phillipgreenii.pre-commit.bundle.enable` defaults to `true`; `false` is an opt-out that installs
  no hooks. `pg-hooks` has no legacy mode: a clone that holds only an old
  `.pre-commit-config.yaml` reports `missing`, and that file is never read, linked or regenerated.

The old `.pre-commit-config.yaml` (a git-hooks.nix-generated **symlink into `/nix/store`**, ADR
[0016](docs/adr/0016-gitignore-generated-pre-commit-config.md)) is no longer produced, but many
clones may still hold one. It MUST NOT be committed. The gitignore rule and the former
`checks.pre-commit-config-gitignored` flake check have been retired (every clone dropped the
symlink), so consumer repos no longer list it in `.gitignore`. Do **not** re-add it to git.
`install-pre-commit-hooks` writes no symlink: it roots a bundle under
`<git-common-dir>/pg-hooks/`.

`flake-modules/checks.nix` no longer auto-contributes a separate `checks.formatting` (removed:
duplicated the nixfmt pass `checks.treefmt` already runs) — `checksHelpers.formatting` is still
available for a consumer that wants a standalone nixfmt-only check.

`flake-modules/pre-commit.nix` is a LIGHT-UPSTREAM module imported by EVERY consumer as
`inputs.phillipgreenii-nix-base.flakeModules.pre-commit`. Any hook added to its base `hooks` set
therefore runs inside every consumer's sandboxed `checks.pre-commit` — not just this repo's. This
bit `pg2-q6i5`: a golangci-lint hook in the base set turned `pn workspace flake-check` RED on
personal, support-apps, AND ziprecruiter. Per-repo hooks belong in each repo's
`phillipgreenii.pre-commit.extraHooks` (with sandbox-skip guards where needed); a base-set hook
needs an opt-in gate (fix `e90c73b` gates golangci on a root `.golangci.yml`, which consumers lack
→ no-op). Corollary: a per-repo `nix flake check` (Tier 1, locked inputs) CANNOT catch a shared-
module change breaking consumers — only `pn workspace flake-check` (Tier 2, sibling overrides)
reveals it.

## Versioning

Custom artifacts version from a per-source content digest, never the repo git rev (ADR
[0006](docs/adr/0006-source-content-digest-versioning.md)). Do not thread a repo `gitHash` into a
package build. The per-source digest now ALSO appears in the derivation `version` for bash and
python builders (matching Go), so it surfaces in `nvd` / the darwin "Package changes" report
(ADR [0011](docs/adr/0011-source-digest-in-derivation-version.md)).

## Mutation testing (`pg-go-mutate`, `pg-go-mutate-tui`)

`pg-go-mutate` reports which assertions a Go package's tests are missing. Every surviving mutant is
an assertion the tests do not make. It is a diagnostic, not a gate: it always exits 0 on a completed
analysis however many mutants survived, records nothing, and tracks no score over time. See the
`go-test-gaps` skill for the workflow. Design: `docs/superpowers/specs/2026-08-14-pg-go-mutate-design.md`.

**It is NOT part of any implementation flow** (operator ruling, Phillip, 2026-10-26, verbatim:
"typical development flows must not invoke mutation tests. mutation tests are something done outside
of standard implementation flows. ie, i may decide to run mutation tests on an app, one package at a
time to generate beads for improvements. each use of mutation tests should be intentional outside of
implementation work. it is used to generate areas which need to be improved"; earlier rulings
2026-10-20 and 2026-10-22). A run costs hours of host load, so an agent MUST NOT run `pg-go-mutate`
or `pg-go-mutate-tui`, or ask for either in a brief, plan, packet, acceptance criterion or validation
step, while implementing, fixing, reviewing or landing code, even scoped to one package. It runs only
when the operator starts it: an analysis of a named package, or a `pg-go-mutate-tui` sweep (below).
Its product is one `P3` triage bead per package, titled `go-test-gaps triage: <pkgPath>`, that names
the package and carries the run's results (the worklist rows, or the report paths when the rows are
too large for a bead body), not a test change. An agent then works that bead: it analyzes the
recorded results, MUST NOT re-run the tool, files one new bead per fix whose acceptance criteria name
each missed path and the test(s) that must exist (linked `discovered-from` to the triage bead, never
a blocking edge), and closes the triage bead with a reason that lists those beads, or says why no
fix is needed (operator ruling, Phillip, 2026-10-26, recorded verbatim on `pg2-tkm9g0`). Closing a
gap is ordinary test-writing, and nothing re-runs the tool (operator ruling, Phillip, 2026-10-26:
"the problem is fixed when a test is written which covers a missed path"; the next analysis or
sweep is the check). Work on the mutation tooling itself MAY run the real tool, but only against a
small synthetic fixture project, never a workspace package and never to confirm a closed gap; such
a tooling self-test is not mutation testing (`nix-overlay`'s `gomu-engine-contract-tests` is one),
and neither is a hand-applied mutant used as a negative control for a test being written.
Whole-package coverage is the sweep's job (below), never a work item's.

The target is a single `.go` file or a package directory (walked recursively) — a file target
guards its containing package. A GUARD failure identifies itself, so a caller can tell "this
target needs assertions" from "it never ran": `10` no test files, `11` not enumerable, `12`
unhealthy (does not vet, or tests already fail on unmutated source), `13` environment
precondition failed (`go` or the pinned engine absent or mismatched), `14` target path absent or
not a directory/file. `3` means every concurrency semaphore slot is held by another mutation run.
`2` remains usage error, and `1` stays reserved for generic/unexpected failure — callers MUST NOT
give `1` a branchable meaning.

Two mechanisms exist so repeated file-granular invocations against the same package stay cheap
and bounded:

- A **per-package guard cache**, keyed on (slugged package dir, package content hash), under
  `${XDG_STATE_HOME:-$HOME/.local/state}/pg-go-mutate/guard-cache/`: a second file in the same
  unchanged package skips re-running the health guard; a cached `FAIL` exits `12` without
  re-running it. Editing any file in the package invalidates the cache.
- An **N-slot semaphore** (`${XDG_STATE_HOME:-$HOME/.local/state}/pg-go-mutate/sem/`, capacity from
  the static config's `concurrency`) replacing a single exclusive lock. Every semaphore-dispatched
  `gomu run` is forced to `--workers 1` and `GOMAXPROCS` is capped to `nproc / concurrency`
  regardless of what the caller passed, so concurrent runs cannot oversubscribe the machine.

Schema and rationale for both, plus the ledger below: ADR
[0027](docs/adr/0027-pg-go-mutate-tui-state-contract.md) (supersedes
[0026](docs/adr/0026-mutation-sweep-state-contract.md)).

`pg-go-mutate-tui` is the sole orchestrator for unattended and multi-file mutation sweeps — an
interactive, file-granular, resumable Go TUI (project/file discovery, a durable ledger with
replay/resume, a dynamic work queue, a concurrent worker pool, popups for the queue/history/beads).
It starts only when the operator launches it (`pg-go-mutate-tui --root <dir>`); no launchd job,
timer or hook starts it, and none SHOULD be added without an operator ruling (Phillip, 2026-10-26:
not ready for it to run full time). It resolves `pg-go-mutate` and `bd` from `PATH`, and they MUST NOT be added as a nixpkgs
`runtimeDep`: `runtimeDeps` are appended with `--suffix`, so listing them could not displace the
machine's wrapper but WOULD supply a silent fallback to an unwrapped `pg-go-mutate` (no engine pin,
no version assertion) or an unmanaged `bd` (losing `BEADS_DOLT_AUTO_START=0`, so it can spawn a
competing dolt server).

Its own ledger, at `${XDG_STATE_HOME:-$HOME/.local/state}/pg-go-mutate-tui/ledger.jsonl`, is an
append-only JSON-lines log replayed (last record per file path) to derive what has already been
analysed at what package hash; that hash is captured once, when a file is selected for work, not
recomputed later. The ledger records STATUS only — `done`, `no-tests`, `failed`, … — and MUST NOT
record a survivor count, a percentage, or any score; that prohibition is the family's, not the
file format's, and binds beads, commit messages, and docs equally, because a worklist is
actionable and a score is not. When every file in a package has a recorded status (all at the same package hash) it files that
package's one `P3` review bead, labeled `go-test-gaps` plus the repo's canonical label (the
`repoLabels` setting, else the repo's own `CLAUDE.md` label; never derived from a path), in the
tracker of the repo that holds the package (`bd -C <repo root>`), and MUST NOT file an epic: an
open epic never leaves `bd ready`. The bead's body names the module, the package path and the
command, carries the worklist rows (or, over bd's 64 KB cap, the per-file report paths) and the
`go-test-gaps` skill's "How to work this bead" block verbatim, and never a survivor/kill count, a
percentage or a score (ADR 0027 decision 5; design §10; `internal/beads`: `Filer`,
`FileTriageBead`). A failed filing is logged and retried on the next recorded file, and at startup the sweep files the
bead of any ledger-complete package that has no `triage-filed.jsonl` marker (a ledger read only: it
never runs `pg-go-mutate` or re-analyses). Its own `/metrics`
endpoint (Prometheus, `127.0.0.1:9464`) and JSONL log likewise expose operational counters only,
never a survivor/kill count. `pg-go-mutate` and `bd` MUST NOT be added to CI, a pre-commit
hook, or any `checks.*` derivation that performs a mutation run — a sweep costs hours and gates
nothing. Design: `docs/superpowers/specs/2026-08-25-pg-go-mutate-tui-design.md`.

### Verifying the engine pin in a post-apply check

The engine guard (`pgm_require_engine`, `modules/pg-go-mutate/lib/pg-go-mutate-lib.bash`) is
observable on BOTH install paths, and the SAME substitution attempt MUST produce OPPOSITE outcomes
on them — so a verification step MUST name which binary it drives:

- **wrapped** — what `homeModules.pg-go-mutate` installs; on `PATH` after an apply, with
  `command -v pg-go-mutate` resolving into a `…-wrapped` store path.
- **unwrapped** — `packages.pg-go-mutate` / `overlays.default`, reached as
  `nix run <repo-base>#pg-go-mutate` (equivalently the wrapper's inner `.pg-go-mutate-wrapped_`
  sibling, which IS that same script — but that filename is `makeWrapper`'s, not a contract).

| Substitution attempt against `pg-go-mutate <pkg>` | wrapped                                | unwrapped                  |
| ------------------------------------------------- | -------------------------------------- | -------------------------- |
| a fake `gomu` earlier on `PATH`                   | MUST still run the pinned store engine | MUST abort, naming the pin |
| `PG_GO_MUTATE_GOMU=<fake gomu>`                   | MUST still run the pinned store engine | MUST abort, naming the pin |

- A check driving the WRAPPED binary MUST expect BOTH attempts to SUCCEED. Expecting an abort there
  is the CHECK's error, not a defect in the wiring: pg2-uk8wi's check 4b asked for one and is
  unsatisfiable by construction (bead pg2-3x7xm).
- The mismatch abort MUST therefore be asserted against the UNWRAPPED entry point, where both seams
  are honoured — and MUST be asserted on the MESSAGE, which names the expected pin and what the
  engine reported, rather than on an exit code alone: that code is `13` since the guard exit-code
  allocation above and was plain `1` before it, so a code-only assertion silently dates the check.
- WHY the wrapped column reads "still run": the wrapper binds `PG_GO_MUTATE_GOMU` and
  `PG_GO_MUTATE_GOMU_VERSION` with `makeWrapper --set` (spec W9), an UNCONDITIONAL export, so it
  closes the env-var vector as well as the `PATH` one — stronger than the check assumed. Should
  either binding become `--suffix`, or stop being emitted, the wrapped column changes and this table
  MUST be re-derived before it is trusted again.

## treefmt markdown formatting (prettier)

treefmt formats markdown/yaml/json with prettier (version UNPINNED — it comes from
`flake-modules/treefmt.nix` via `programs.prettier.enable = true`, so it tracks nixpkgs).
prettier is NON-IDEMPOTENT on some markdown: wide-unicode tables plus star-emphasis next to
underscored identifiers need 2+ passes to reach a fixed point. A file committed at a non-fixed
point reds BOTH `nix flake check` (`checks.treefmt`) and prek — they run the IDENTICAL
prettier, so it is never a version skew. Always run treefmt/prek TO CONVERGENCE before committing
markdown. Decision (Phillip, after `pg2-qe48`): prettier was chosen only as the treefmt-nix
batteries-included default, never vetted for markdown idempotency — if non-idempotency recurs,
evaluate switching the markdown formatter (dprint or mdformat via treefmt `extraPrograms`) in
`flake-modules/treefmt.nix` here, instead of chasing prettier fixed points.

## Consumer input alignment

The alignment machinery VERIFIES consumer input alignment; it does NOT converge revs. Each
heavy-upstream overlay flakeModule (`flake-modules/overlays/{unstable,llm-agents,vscode-extensions,flox}.nix`,
exposed as `flakeModules.*-overlay`) reads the CONSUMER's own input and registers
`phillipgreenii.alignment.requires += [that input name]` — this repo deliberately does NOT own
those inputs. The consumer-input-alignment check (`flake-modules/checks.nix`) reads the
accumulated requires from the consumer's top-level `flake.lock` and FAILS if a required input is
missing from `.nodes.root.inputs` or has duplicate `<name>_N` nodes. `follows` is exactly how you
SATISFY the check — ad-hoc follows ARE the intended dedup tool. Importing an `*-overlay`
flakeModule therefore obligates the consumer to declare that input at top level and dedup
downstream copies onto it via follows.

Policy (workspace audit `pg2-qt7u`): standalone per-repo `flake.lock` drift on third-party inputs
is EXPECTED; convergence happens at the terminal repo (phillipg-nix-ziprecruiter) via follows.
Intentionally INDEPENDENT inputs — do not "align" these: `flox` (own cache `cache.flox.dev`; MUST
NOT follows-override its nixpkgs or it rebuilds from source); `llm-agents` (own cache
`cache.numtide.com`; do NOT force its nixpkgs to follow); `nixpkgs-unstable`
(cache.nixos.org-backed, double-realize is cheap).

## pn workspace: building ONE repo from a worktree

`pn workspace build`/`apply`/`info` CANNOT target a single repo's worktree: repo-path resolution
always joins `<workspace_root>/<repo-name>` — that repo's CANONICAL clone — no matter which
directory `pn` was invoked from. Running any of the three from inside a plain `git worktree` (not
a coordinated workforest set) therefore silently validates the canonical checkout, never the
worktree — so it is NOT a valid pre-land gate for worktree-based work on that repo (bead
pg2-9ova0). Empirically confirmed 2026-08-18: a syntax-breaking edit made ONLY inside a throwaway
worktree (which independently failed `nix flake metadata` run directly against that worktree) did
not fail `pn workspace build`/`info` when run from inside that same worktree — see bead pg2-9ova0
for the full transcript.

RE-VERIFIED against `modules/pn` @ main `127bd5eb93a83d6edf5ed67bae88d5c5dd40c289` (2026-08-18,
bead pg2-9ova0) — the prior claim below still holds, and is narrower than it may have sounded:

- `PN_WORKSPACE_OVERRIDE_PATHS` does NOT affect `build`/`apply`/`info`.
  `workspace.ParseOverridePaths`/`parseOverridePaths`
  (`modules/pn/internal/workspace/overridepaths.go:15,53`) has exactly **three** callers
  repo-wide, all in `internal/workspace/overridepaths_test.go` (confirmed via
  `git grep -rn "ParseOverridePaths"` across the whole repo, not just `modules/pn`). No CLI `RunE`
  handler calls it, and no command registers a `--override-path` (or any array/slice) flag:
  `workspaceBuildCmd`/`workspaceApplyCmd` construct `workspace.BuildOptions{Terminal: *terminal}` /
  `workspace.ApplyOptions{Terminal: *terminal}` with no `OverridePaths` field set
  (`internal/cli/workspace.go:202,220`), and `workspaceInfoCmd` doesn't accept overrides at all —
  `Info()` takes no options whatsoever.
- This is narrower than "dead code" sounds: the `OverridePaths map[string]string` field on
  `BuildOptions`/`ApplyOptions` IS real, tested, production logic — consumed by
  `Workspace.Build`/`Workspace.Apply` and their helpers (`build.go:47,53`; `apply.go:38,49,101`;
  `helpers.go:94`), and documented in-place as the "override-path apply / coordinated-worktree
  flow" (`apply.go:212`, `info.go:87`, `updatecache.go:101,103`). It is ONLY the CLI _surface_ for
  it — a flag, or reading the env var — that was never built. A 2026-06-01 design plan
  (`docs/superpowers/plans/2026-06-01-pn-workspace-build-apply.md`, ~L1683-1751) shows a
  `--override-path name=path` flag WAS designed for exactly this, wired through
  `ParseOverridePaths`, but that step's own checkboxes are unchecked and it was never implemented
  — the design apparently pivoted to the coordinated-workforest-set mechanism below instead.
- Working as designed, not a separate bug: treat `PN_WORKSPACE_OVERRIDE_PATHS`/`--override-path`
  as unsupported CLI surface until someone deliberately wires it up (a plausible, narrowly-scoped
  follow-up — NOT attempted here: it touches CLI flag surface used workspace-wide, so pg2-9ova0
  didn't do it speculatively; see bead pg2-9ova0 for the follow-up recommendation).

pn builds against worktrees only via a coordinated workforest set (`pn workspace workforest add`),
where ALL repos resolve to set worktrees on the same branch — it cannot mix one repo-from-worktree
with canonical siblings. WORKAROUND: invoke `nix build --no-link .#darwinConfigurations.<host>.system`
(never `darwin-rebuild build`, which leaves a `./result` GC root) directly from the terminal repo, replicating pn's sibling
`--override-input <alias> git+file://<path>` flags by hand with the target repo's path swapped to
the worktree path — or simply run `nix flake check`/`nix build` directly INSIDE the worktree: that
never routes through pn's repo-path resolution, so it is worktree-correct by construction.
