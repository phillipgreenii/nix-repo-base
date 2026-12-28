---
name: pn-workspace-rules
user-invocable: false
description: >-
  Use when working in a repo that participates in a `pn-workspace.toml` /
  phillipgreenii nix-* workspace — ANY repo whose flake is declared as a project
  in the workspace. Fires on: running `pn workspace build`, `pn workspace apply`,
  `pn workspace flake-check`, `pn workspace update`/`upgrade`, `pn workspace
  init`/`clone`/`lock`, `pn workspace rebase`/`push`/`status`/`format`/`tree`, or
  any other `pn workspace` verb; deciding whether/when to push a nix-* branch;
  editing `flake.nix` inputs or flake locks across the nix repos; coordinated git
  worktrees / coordinated workforest sets spanning the nix repos; cross-repo
  flake-input changes where one workspace repo's output is consumed by another;
  and the completion gate of "is my task in a pn-workspace repo actually done."
  Also fires when the session's working directory is a directory containing
  `pn-workspace.toml` (the non-git workspace root); when about to plan, design,
  add or change files in ANY repo declared in that workspace; when the task is
  on the `pn` tooling itself (`modules/pn`, `pnwf`, or `pn workspace`
  apply/build behaviour); and when you see `pn-workspace.toml`,
  `pn-workspace.lock.json`, `PN_WORKSPACE_ROOT`, `--terminal`, or
  `--override-input` and need the workspace conventions. Do NOT use for generic nix work unrelated to the `pn` workspace
  tooling.
---

# pn-workspace Conventions for Agents

Rules for AI agents working inside a `pn-workspace.toml` workspace. These apply to ANY repo whose flake is declared as a project in the workspace.

For concrete end-to-end user journeys (the commands a user runs, expected success/error outcomes, and the smoke scenario that exercises each), see `USER_JOURNEYS.md` in this skill directory.

## Starting a change

Before planning or editing in any repo of the workspace, from the workspace root (a directory holding `pn-workspace.toml`, which is NOT a git repo):

- Use the `fork-workforest` skill (`pn workspace workforest add`, with `--repos <a,b>` for a subset of repos) to get isolated worktrees. `EnterWorktree` and `git worktree add` do not apply at the non-git root.
- Finish with the [Completion Gate](#completion-gate) (including `pn workspace doctor`), then land with the `land-workforest` skill.

## Cardinal Rule

**Never modify `flake.nix` to point input URLs at local paths.** `pn workspace build/apply/flake-check` inject `--override-input <alias> git+file://<local-path>` at build/eval time — the lock file and flake.nix stay clean. Local-path URLs in `flake.nix` break every other consumer (CI, teammates, future you on another machine).

## `main` Means Local Main — the Worktree Merge-Back Flow

In this multi-agent workspace an **unqualified "main" — and any bare "merge", "rebase", "commit to main", or "land" — means the repo's LOCAL `main`, never `origin/main`.** When a request could mean either, ASK. Convention: the user says "remote main" or "`origin/main`" when they mean the remote; everything else is local.

**Canonical-checkout invariant.** Each repo's `main` branch may only ever be checked out at its **canonical** clone (`<workspace_root>/<repo>`), and the canonical should generally always be sitting on `main`. Parallel agents integrate through local `main`; a canonical left on a feature branch (or dirty) breaks their merge-back. Therefore:

- **Branch work happens in a worktree, never on the canonical.** If you are told to "create a branch", the implicit instruction is to create it in a **worktree** (`git worktree add`, or `pn workspace workforest add` for a coordinated cross-repo set) — do NOT `git checkout -b` on the canonical.
- Finding the canonical unexpectedly off `main` or dirty is a stop-and-report (see [Asymmetric-defer recovery](#asymmetric-defer-recovery)) — do not reset, re-checkout, stash, or otherwise work around it.

**The integration flow (this is NOT a pull request):**

1. Work in a **worktree / workforest** off local `main`.
2. Verify the change as much as possible in the worktree (see [Completion Gate](#completion-gate) — and its worktree caveat: the cross-repo flake check and the system build validate the repo's canonical checkout, not this worktree).
3. **Rebase the worktree FROM local `main`** (`git rebase main`, or `pn workspace rebase main` for a set) — rebase onto _local_ main, NOT `origin/main`.
4. **ff-only merge the worktree back to local `main`** (`git -C <canonical> merge --ff-only <branch>`); for a coordinated set use the `land-workforest` skill (see [Coordinated Workforest Sets](#coordinated-workforest-sets)).

**Pushing local `main` → `origin/main` is a WHOLLY SEPARATE, deliberate step.** Nothing reaches `origin/main` without first flowing through local `main`. In particular:

- Do NOT rebase local `main` onto `origin/main` as part of landing work — that couples the integration point to the remote sync. Syncing local `main` with the remote (both directions) is its own process, done only when explicitly asked.
- Landing and pushing stay two separate STEPS: do not fold the push into the merge itself. The push needs no separate request, though: pushing is allowed by default per [When to Push](#when-to-push) below.

## Expected (Acceptable) Warnings

`pn workspace build` and `pn workspace apply` print Nix's `warning: not writing modified lock file` on the **success path**. This is **benign and expected** — do not treat it as an error and do not re-investigate it.

**Why it appears:** the warning comes from Nix, not from `pn`. Because every build/apply injects `--override-input <alias> git+file://<local-path>` for each workspace sibling (see Cardinal Rule above), the lock Nix evaluates differs from the committed `flake.lock`. Nix detects the divergence and, since flake inputs were overridden on the command line, intentionally does **not** persist the modified lock — so it warns instead.

**One bullet per overridden input.** Nix emits a separate `not writing modified lock file` line for each `--override-input`. An input STILL appears even when its local rev matches what `flake.lock` records: the redirect from a `github:` (or other) URL to `git+file://` is itself counted as a change, and the override emitter performs no rev-equality check (`helpers.go:55-91` adds one override per consumer edge unconditionally).

**Why it MUST NOT be suppressed in code:**

- No Nix flag silences just this warning. `--no-warn-dirty` is unrelated (it targets dirty-git-tree warnings, not lock divergence).
- `pn` streams Nix's stderr verbatim — it does not parse or filter it (`build.go:56`, `apply.go:81` pass the live sink straight through to `exec.go:79-81`'s `io.MultiWriter`, which copies stderr unmodified).
- Filtering this one line would be brittle and could mask a **real** lock-divergence warning that signals an actual problem.

**Policy:**

- You MUST treat `not writing modified lock file` as a normal, expected line on a successful `pn workspace build`/`apply`.
- You MUST NOT "fix" it by writing local paths into `flake.lock` (the lock equivalent of the Cardinal Rule violation). Doing so corrupts the lock for every other consumer.
- You SHOULD NOT add stderr filtering to `pn` to hide it, for the reasons above.

## Adding behaviour

A change to `pn workspace apply` or `build` semantics MUST update this skill's apply section (`activate_command` and the apply pipeline description), `USER_JOURNEYS.md` and `modules/pn/README.md` in the same set.

## Completion Gate

After completing a task in a `pn-workspace.toml` project you MUST validate it before declaring it complete — but match the validation to the change's **blast radius**. `pn workspace build` assembles the entire host system at the shared workspace root; it is the heaviest target and the one every session contends on, so running it unconditionally serializes concurrent task-completions (slow, and the reason multiple wrap-ups hang on each other). Run the lightest step that actually exercises what you changed.

**A full `nix flake check` is NOT a per-change or land-time gate** (operator ruling, Phillip, 2026-10-01; bead `pg2-pla9d.1`). This overrides any older rule — including a not-yet-reapplied deployed copy of the global agent rules — that tells an agent to run a full `nix flake check` per change, before committing, or at land. The automatic gates are the commit's own pre-commit hook run (which includes the `run-unit-tests` hook for the touched projects) and, at land, `ff-merge-to-main`'s FF-1b `pg-hooks run pre-land` run over the branch diff (a stale bundle still runs; with no bundle, `pg-hooks` exits 13 and FF-1b skips the hooks, relaying its one notice line in the land outcome and continuing to FF-2, and links, copies, regenerates or builds nothing; a broken bundle, exit 12, or any other unexpected exit status halts the land as `stopped:precommit-branch-diff-failed`), then FF-1c's eval-only `pre-land-eval` check (a caller of `pn workspace flake-check --no-build`; it runs where the repo configures it as a land hook (the old per-clone `pgii-integrate-branch.preLandEval` key is retired), evaluates `checks`, `packages` and `devShells` and builds none of them, is NOT a full `nix flake check`, and an `eval-failed` verdict halts the land as `stopped:eval-failed`, which is agent-fixable). Repos with cloud CI (`phillipg-nix-repo-base`, `phillipgreenii-nix-support-apps`, `phillipgreenii-nix-personal`, `nix-overlay`; CI workflows verified active on base and overlay with `gh api` on 2026-10-28) keep CI as their whole-repo gate. `phillipgreenii-nix-agent-support` and `phillipg-nix-ziprecruiter` have no cloud CI, so those two hooks are their only automatic test runners — an interim risk the operator accepted; failures first seen at apply or in CI are the signal to bring CI back.

On top of those automatic gates, pick the step with this checklist, top to bottom — first match wins:

1. **Did the change touch the assembled system** — `darwinConfigurations` / darwin or home-manager modules, or system module wiring (wherever the module is defined, including a consumed repo) — **or are you about to `apply`/`upgrade`?** → **System build** (REQUIRED). Only a full build realizes the host system; `flake check` evaluates the config (and builds its `checks`) but does not realize the system derivation, so a change that evaluates clean can still fail to build.
2. **Does every repo you edited have no consumer** — it never appears as an indented child in `pn workspace tree` (equivalently, it is not a `target` in any `pn-workspace.lock.json` edge)? In this workspace only the terminal `phillipg-nix-ziprecruiter` qualifies. → **Targeted checks** (MAY).
3. **Otherwise** you edited a repo something else consumes — the common case; every non-terminal repo here feeds at least the terminal. → **Targeted checks** (MAY), plus the **Cross-repo flake check** (RECOMMENDED before landing a cross-repo set). A per-repo check cannot catch consumer-side breakage: a consumer evaluates against its _locked_ input, not your local edit.

| Step _(older name)_                        | Level                                                                                  | Command                                                                                                                                                                   | What it does                                                                                                                                                         |
| ------------------------------------------ | -------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Targeted checks** _(was Tier 1)_         | MAY; SHOULD when you touched shared infrastructure (e.g. a flake module others import) | `nix build --no-link .#checks.<system>.<name> -L` for the checks relevant to your change (add `nix build --no-link .#<pkg>` for a changed package), run in the background | builds only the named derivations against the repo's locked inputs; touches the fewest derivations, so concurrent runs on different repos barely overlap             |
| **Cross-repo flake check** _(was Tier 2)_  | RECOMMENDED before landing a cross-repo set; not a gate                                | `pn workspace flake-check`, or inside a coordinated set the `validate-workforest` skill                                                                                   | runs `nix flake check` in every repo with `--override-input` pinning siblings to your local clones — catches consumer-side breakage without building the host system |
| **System build** _(was Tier 3, pre-apply)_ | REQUIRED before `apply`/`upgrade` and for a change to the assembled system             | `pn workspace format` _(optional `nix fmt`)_, then `pn workspace build`                                                                                                   | builds the full host darwin system — the only step that realizes the assembled system; reserve it, and do not run it from several sessions at once                   |

**Disk headroom (exit 73).** `pn workspace build`, `apply` and `upgrade` refuse to start when the nix store volume lacks headroom (the floor plus a growth allowance, 34 to 40 GiB free). Exit **73** means the build did NOT run: it is not a FAILED build, and the code MUST NOT be "fixed" in response. Do not retry in a loop and never ask for or pass `--allow-low-disk` (an operator-at-a-terminal override; it exits 2 without a terminal). Park the bead with the precondition key `pn-rebuild-disk-headroom` (precondition: `df -k /nix` shows at least the required figure in the refusal message, or `pn workspace build` in that root no longer exits 73). A bead whose change is itself a disk fix (it frees space or reduces growth) is escalated to the operator instead of parked, because that wait is circular.

**Single-flight lock.** `pn workspace build` and `apply` take flock locks under `$XDG_STATE_HOME/pn/locks/` so two runs cannot overlap: an **apply key** (host-wide: one apply per terminal and host, from any workspace root; a build fails while an apply holds it, even from a workforest set) and a **build key** (per workspace root and terminal: two builds in one directory conflict, builds in different roots do not; an apply also holds its own root's build key). A refused run exits **75** and names the holder (pid, verb, root, start time). Do not retry in a loop: wait for the holder, or pass `--wait=<duration>` (for example `--wait=5m`) to block up to that long; a bare `--wait` waits indefinitely. The value MUST be written with `=`; `--wait 5m` is rejected. The lock is released when the holder exits, even by SIGKILL. `pn workspace flake-check` is NOT covered by this lock.

Run heavy nix commands (`nix build`, `pn workspace flake-check`) in the background, and only the checks relevant to your change. If a step you ran fails the task is not complete: fix it (in this or the consuming project) and re-run that step. If a heavier step — or apply, or CI — later surfaces breakage a lighter one missed, your change's blast radius was larger than you classified — validate with the heavier step from then on. `pn workspace build`/`apply` never run `nix fmt` themselves; run `pn workspace format` first if you want it.

**Worktree caveat — the cross-repo flake check and the system build are NOT worktree-aware for a single repo, with one exception: `pn workspace flake-check --no-build <worktree-path>`.** That eval-only land check (FF-1c's engine) takes a positional `<repo-or-path>`, and a path to a repo or one of its git worktrees evaluates that worktree (`--rev <rev>` evaluates a commit instead of the working tree); it proves evaluation only, builds nothing, and is not a substitute for the targeted checks below. Without `--no-build`, `pn workspace flake-check` and `pn workspace build` resolve every workspace repo's path as `<workspace_root>/<repo-name>` — always that repo's **canonical** clone — no matter which directory `pn` was invoked from. If you did the edit in a plain `git worktree` of the repo under test (the [Worktree Merge-Back Flow](#main-means-local-main--the-worktree-merge-back-flow) above, NOT a coordinated workforest set) and then run either of them from inside that worktree, `pn` silently validates the **canonical checkout's** content for that repo — your worktree's changes are never evaluated, and the gate PASSES VACUOUSLY. `pn workspace info` run the same way confirms it: it prints the canonical path for every repo, never the worktree you are standing in. `PN_WORKSPACE_OVERRIDE_PATHS` does **not** rescue this — see its row in [Environment Variables](#environment-variables): it is parsed only by `modules/pn`'s own unit tests, not by any `build`/`apply`/`info` code path, so setting it has no effect here (re-verified against `modules/pn` @ main, bead pg2-9ova0; see repo-base's own `CLAUDE.md` "pn workspace: building ONE repo from a worktree" for the full citation).

- **Single repo, no coordinated set:** targeted checks (`nix build --no-link .#checks.<system>.<name>`, or `nix flake check`, run directly inside the worktree) ARE worktree-correct — they never route through `pn`'s repo-path resolution. To run ONE check with the workspace sibling overrides (the usual need when the committed `flake.lock` is stale), run from the workspace root: `PG_NIX_LOG_ALLOW_UNMATCHED_OVERRIDE=1 pn workspace nix -- build --no-link 'git+file://<worktree-abs-path>#checks.<system>.<name>'`. Rules: (a) `pn workspace nix` runs nix with the workspace root as its directory, so `.` never names the worktree; always pass the explicit `git+file://` ref. (b) pn injects an override for every sibling and `pg-nix-log-wrapped` rejects those the target flake lacks (exit 3) unless `PG_NIX_LOG_ALLOW_UNMATCHED_OVERRIDE=1` is set; the overrides that match are still applied. (c) `git+file` ignores untracked files, so `git add` new files first. (d) A stale committed lock is not a reason to stop or to hand-type `--override-input` flags: use this command. (Verified 2026-12-16: this exact form, run from the workspace root against a worktree ref, built `checks.aarch64-darwin.docs-hooks-names-in-sync` with exit 0 and printed one store path; the derivation was built, not cached, so it evaluated the worktree content. One harmless unmatched-override warning printed per sibling the target flake lacks.) The approver does not auto-approve `pn workspace nix -- <args>`, so an unattended `dontAsk` session cannot run this recipe; it is for interactive sessions unless the approver gains a rule for it. For a system-build-equivalent check, use the WORKAROUND in repo-base's `CLAUDE.md`: invoke `nix build --no-link .#darwinConfigurations.<host>.system` (never `darwin-rebuild build`, which leaves a `./result` GC root) directly from the terminal repo, replicating pn's `--override-input <alias> git+file://<path>` flags by hand with the target repo's path swapped to the worktree path.
- **Cross-repo work:** use a coordinated workforest set (`pn workspace workforest add`) instead — see [Coordinated Workforest Sets](#coordinated-workforest-sets). Every verb there, including the cross-repo flake check and the system build, IS worktree-aware, because the whole set (not one repo) is rooted at set-relative worktree paths.

After the step(s) you ran pass, run `pn workspace doctor` as a final consistency gate before declaring the task done — it verifies that the workspace will build consistently locally and on remote.

## Workspace Lifecycle: Three Commands

A pn workspace is bootstrapped and maintained with three separate commands:

### 1. `pn workspace init`

Scans the workspace root for existing git repos and reconciles them into `pn-workspace.toml`. Config-only: does NOT clone repos and does NOT write a lock file. Run this when repos already exist on disk but are not yet in the TOML config.

After the reconcile, init also probes each cloned repo that does not declare `{nix_run install-pre-commit-hooks}` for an `install-pre-commit-hooks` flake output and offers to add the per-repo event hook `[[repos.<key>.hooks]]` (`when = ["post-clone", "post-rebase", "post-update", "post-upgrade"]`, `run = ["{nix_run install-pre-commit-hooks}"]`) that opts the repo into the hook bundle (ADR 0032). `--yes` accepts every candidate; on a terminal each is prompted (default No); otherwise nothing is written and one advisory names the candidates. Writing re-serializes the TOML and drops hand-written comments. `--no-detect-hooks` skips the probe.

### 2. `pn workspace clone`

Clones repos listed in `pn-workspace.toml` that are missing on disk. Idempotent: repos already cloned are skipped. Run after writing or editing `pn-workspace.toml` to get repos onto disk.

### 3. `pn workspace lock`

Evaluates each cloned repo's `flake.nix` inputs, discovers workspace dependency edges (by matching input URLs to workspace repo remote URLs), resolves the terminal repo, and writes `pn-workspace.lock.json` atomically. Exits non-zero and preserves the existing lock file if validation errors occur (e.g. `missing_terminal`, `terminal_not_sink`).

## Config and Lock Files

- **`pn-workspace.toml`**: Declares repos, workspace settings (terminal, build and activate commands, etc.), and hooks. The `workspace.terminal` key names the repo whose flake is the build/apply target.
- **`foundation = true`** (optional, per `[repos.<key>]`): the repo is consumed OUTSIDE the flake graph (e.g. the Go module `phillipgreenii-x`, pinned via consumers' `go.mod`, which `pn` cannot see). A foundation repo is ordered BEFORE every non-foundation repo (`Lock.Order`, `push`, land); its own flake-input edges stay in the lock but do not constrain ordering. It MUST NOT be the terminal. After editing the key run `pn workspace lock` (the disk lock is not invalidated by a key toggle; `doctor` `lock-current` flags the drift), and land/apply a `pn` that understands the key BEFORE adding it (an older `pn` ignores it silently). See ADR-0033.
- **`pn-workspace.lock.json`**: Records dependency edges (consumer → alias → target triples), topological order, per-repo flake paths, and the terminal repo. Written by `pn workspace lock`.

The `input-name` field on `[repos.*]` sections has been removed. Alias names are now derived automatically from each consumer's declared flake input aliases at lock time. If you see an error about `input-name`, remove that field from `pn-workspace.toml`.

**`activate_command` is required** (ADRs 0038, 0041 and 0042). `pn workspace apply` has one flow and fails with `workspace.activate_command is not set in pn-workspace.toml` without it. There is no `apply_command` and no `--apply-command`; a leftover `apply_command` line in the toml is an ignored unknown key. Apply asks for sudo first, then builds and activates unattended (ADR 0042). Apply builds as YOU (the `build_command` expansion, wrapped, in a private `~/.local/state/pn/apply-build/run-*` directory removed afterwards, so `build_command` MUST be a `darwin-rebuild build` or `nixos-rebuild build` that leaves `./result` in its cwd), validates the resulting `/nix/store` path, probes it (darwin: `darwin-rebuild --help`; NixOS: `switch-to-configuration` with no arguments), and then runs only two root steps through sudo: `nix-env -p /nix/var/nix/profiles/system --set <out>` (hard-coded, not templated) and the `activate_command` expansion (on NixOS wrapped as `nixos-rebuild switch --sudo` runs it, under `systemd-run` when systemd is present, ADR 0043). Any preflight, directory or probe failure is an error before a root step; there is no fallback and no root build. The platform comes from the program named in `activate_command`, not from the host. Examples:

```toml
# darwin
build_command = "darwin-rebuild build --flake {terminal_nix_dir}#{hostname}"
activate_command = "sudo {out}/sw/bin/darwin-rebuild activate"

# NixOS (verified on a NixOS 26.05 host, ADR 0043; the template MUST be exactly this, only `switch`)
build_command = "nixos-rebuild build --flake {terminal_nix_dir}#{hostname}"
activate_command = "sudo {out}/bin/switch-to-configuration switch"
```

`{out}` is valid only in `activate_command`; its `argv[0]` MUST be `sudo` and its program one element beginning with `{out}/`. Other placeholders: `terminal_repo_dir`, `terminal_nix_dir`, `terminal_nix_relative_path`, `hostname`, `builder` (`nixos-rebuild` on NixOS, `darwin-rebuild` on darwin). `pn-workspace.toml` lives in the non-git workspace root, so this setting is not version-controlled: a `pn workspace init`/`clone` regen could drop it, so re-check it after either. The nix JSONL of an apply is in your own `~/.local/state/pn/nix-logs`, and the apply log's trailer has `failed_step`. The enforcer never deletes the key; any rewrite of the toml needs `pn workspace allow` afterwards. Agents still MUST NOT run apply.

### Adopting a new hookable command (forward-compat two-step)

An unknown hook `when` event (`[[hooks]] when=['<phase>-<command>']` naming a command the
**currently deployed** `pn` doesn't know) is a **hard config-load error** by design — and config
load runs on **every** `pn workspace` subcommand, including the `apply` that would deploy a newer
`pn`. So you **MUST NOT** forward-declare a hook for a command only a newer `pn` will add: doing so
bricks the current `pn` and blocks the very apply that would fix it (bd pg2-mbi5). Adopt a
new-command hook in **two applies**: (1) land + `apply` the new `pn` **without** the new
`when=['<phase>-<newcmd>']` entry; (2) add the entry in a second commit + `apply` again (then run
`pn workspace allow` once, since editing the TOML re-arms the trust gate). If already wedged: remove
the offending event, `apply` to deploy the new `pn`, then re-add + `apply`. Full rationale + why
warn+skip was rejected: repo-base ADR-0019 §"Amendment: forward-compat of unknown hook events".

## --terminal Flag

Every `pn workspace` subcommand accepts `--terminal <name>` to override `workspace.terminal` for that invocation. This is a persistent flag on the `workspace` group.

- **Required-terminal commands** (build, apply, tree, update): Error with a standard message if no terminal is configured and no flag is given.
- **Optional-terminal commands** (init, clone, lock, rebase, push, format, status, flake-check, pre-commit-check): Warn once and continue if no terminal is configured.

## In-Memory Lock Fallback

Commands that need a topological order (rebase, push, status, flake-check, pre-commit-check, update) derive the order in memory if no lock file exists on disk or the disk lock is stale (does not cover the current repo set). This uses `deriveLock` to evaluate flake inputs and build edges without writing anything to disk. The result is the same as with a current lock file, just slower (requires nix eval per repo). To persist the derived order, run `pn workspace lock`.

## Builds and Validation

| Goal                                       | Use                                              | Don't use                                                                                 |
| ------------------------------------------ | ------------------------------------------------ | ----------------------------------------------------------------------------------------- |
| Build the system (current host)            | `pn workspace build`                             | `darwin-rebuild build`, `nix build .#darwinConfigurations.<host>.system`                  |
| Activate the system                        | the **user** runs `pn workspace apply`           | NEVER invoke from agent context                                                           |
| Run `nix flake check` on a project         | `nix flake check` inside a project dir           | (no special wrapper needed)                                                               |
| Run `nix flake check` across every project | `pn workspace flake-check`                       | a loop of per-repo `nix flake check` (neither is a per-change gate — see Completion Gate) |
| Build a single package                     | `nix build --no-link .#<pkg>` inside the project | (no workspace-level wrapper)                                                              |
| Pre-commit checks across all repos         | `pn workspace pre-commit-check`                  | per-repo `pre-commit run --all-files`                                                     |
| Update flake locks across all repos        | `pn workspace update`                            | per-repo `nix flake update`                                                               |
| Relock only workspace-sibling inputs       | `pn workspace update --scope siblings`           | full `pn workspace update` (bumps nixpkgs/third-party too)                                |
| Relock every flake input, skip the scripts | `pn workspace update --scope flake`              | `pn workspace update` (`full` also runs every repo's `update-locks.sh`)                   |
| Publish, converging sibling locks          | `pn workspace push`                              | `pn workspace update` (local-only — it never pushes; ADR 0023)                            |

## When to Push

**Pushing is allowed by default** (operator ruling, Phillip, 2026-12-27, verbatim: "I want to update docs so that the default is that agents can push. if there is a reason a push isn't to be allowed, then it will be explicitly noted then or it will be configured on the repo itself as a hook." and "just as git push is approved, similar commands, like pn workspace push should also be enabled by default. also push --force-with-lease is allowed without approval. local only land can push."). An agent MAY run `git push`, `git push --force-with-lease` on a feature branch it owns, and `pn workspace push` without asking. A primary branch takes plain push only (never `--force-with-lease`, `--force` or a `+refspec`). A push is withheld only where the repo's `CLAUDE.md`/`AGENTS.md`, a bead or a brief says so, or the repo enforces it with a hook; an agent that meets one MUST stop and report, and MUST NOT bypass it (never `--no-verify`, including `pn workspace push --no-verify`).

You don't need to push branches for builds to work: `pn workspace build/flake-check` operate on the local working tree. A failing remote build is **not** a reason to push agent-only branches.

**Working in the workspace with its overrides is SUFFICIENT; nothing blocks on a push or a relock** (operator ruling, Phillip, 2026-10-09). `pn workspace build/apply/flake-check` inject `--override-input <alias> git+file://<local-clone>` for every workspace sibling, so a change that is landed locally but unpushed, or a consumer's `flake.lock` that still pins an older sibling rev, is already built from the local clones. Publishing and relocking are therefore never prerequisites: an agent MAY push (above), and the operator relocks on their own schedule.

- A green `pn workspace build` (or `flake-check`) is the completion bar for workspace work. An agent MUST NOT treat "not yet pushed" or "not yet relocked" as unfinished work, MUST NOT report it as a blocker, and MUST NOT park, defer, `human`-label, or add a blocking edge to a bead because of it.
- An agent MUST NOT file a bead whose job is only to push or relock, and MUST NOT make another bead depend on one. A bead that exists today solely to await a push or relock is moot for dependents: its dependents are unblocked by the overrides.
- A verification MUST run with the overrides (`pn workspace build`, `pn workspace flake-check`, or a hand-built `--override-input` command per the worktree workaround in the repo's `CLAUDE.md`). A plain locked eval (`nix eval --no-write-lock-file`, a bare `nix build` against the committed `flake.lock`) answers a different question — how the published lock resolves — and its failure is NOT a reason to block work, only a note that a relock will be needed when the operator publishes.
- This does not relax the other restraint: an agent still MUST NOT run `pn workspace update` or `apply` on its own initiative. `pn workspace push` is allowed (above).

**`pn workspace push` is the ONLY thing in this workspace that pushes.** `pn workspace update`
(any `--scope`, and the `--siblings-only` alias) is local-only — it fetches and relocks, and never writes to a remote
(ADR 0023). `push` is also the only thing that CONVERGES workspace-sibling flake locks across
repos: per repo in topological order it relocks that repo's sibling inputs onto their upstreams'
current remote tips, commits the bump, then pushes — so a consumer picks up the tip its dependency
published moments earlier in the same run. The two halves cannot be separated: a flake.lock can only
pin a rev that is already on a remote, so the relock has to sit between the pushes.

Consequences worth knowing before you run it:

- It is no longer a pure git command — it evaluates nix per repo that has sibling inputs. Use
  `pn workspace push --no-siblings` for a plain publish with no lock propagation.
- It refuses to relock a repo with uncommitted changes (the relock ends in a commit) and stops,
  naming the repo. Commit/stash, or use `--no-siblings`.
- Inside a coordinated workforest set it skips the relock and just publishes the set's branches;
  propagation is a canonical-clone operation.

## Command Surface Cheat-Sheet

Workspace-level (operate on every repo in the workspace):

```text
pn workspace init [--yes] [--no-detect-hooks]  Scan for git repos; reconcile into pn-workspace.toml; offer install-pre-commit-hooks hook
pn workspace clone                       Clone repos from pn-workspace.toml missing on disk
pn workspace lock                        Derive and write pn-workspace.lock.json
pn workspace build                       Build the current host's system config
pn workspace apply                       Activate (USER ONLY)
pn workspace pre-commit-check            Run pre-commit checks across all repos
pn workspace flake-check                 Run `nix flake check` across all repos (builds the checks)
pn workspace flake-check --no-build [<repo-or-path>]  The land check: evaluate drvPaths with sibling overrides, build nothing, no relock
pn workspace doctor                      Audit workspace against build-equality invariant; optionally repair safe drifts
pn workspace update                      Relock flake locks across all repos, worktree-isolated by default; LOCAL-ONLY, never pushes (terminal required)
pn workspace update --in-place           Same, but directly on primary main (old behavior; required inside a workforest set)
pn workspace update --scope siblings    Relock ONLY the workspace-sibling flake inputs, from their remotes (skip update-locks.sh); local-only; `--siblings-only` is an alias
pn workspace update --scope flake       Relock every flake input (siblings + nixpkgs + third-party), skip update-locks.sh; local-only
pn workspace update --scope full        update-locks.sh, then every flake input (the CLI default)
pn workspace explain [<trace-id>]       Report where a run spent its time, from its Tempo trace (default: newest update run for this root); exit 3 nothing to explain, 4 run has no run_end (use `--partial`), 5 Tempo unreachable, 75 not ingested yet (retry)
pn workspace upgrade                     Update + apply (USER ONLY for the apply step)
pn workspace upgrade --in-place          Update phase runs directly on primary main instead of in an isolated worktree
pn workspace rebase                      Rebase each repo onto its remote tracking branch
pn workspace rebase <branch>             Rebase each repo onto a local ref (no fetch)
pn workspace format                      Run `nix fmt` in each workspace repo
pn workspace push                        Publish each repo: relock its sibling inputs, then push, in topo order (agents MAY run it; see "When to Push")
pn workspace push --no-siblings          Same, but skip the sibling relock — plain publish, no lock propagation
pn workspace push --set-upstream         Push and set upstream for repos with no remote branch yet; remote resolved via convention chain
pn workspace push -u                     Same as --set-upstream (short flag)
pn workspace push -u --remote <name>     Same, but override the remote for all repos (skip repo if remote absent)
pn workspace status                      Per-repo working-tree summary
pn workspace tree                        Print the workspace dependency DAG (terminal required)
pn workspace nix -- <nix args>           Run nix with --override-input flags injected (no terminal: the unique sink, e.g. in a subset set)
pn workspace discover                    List workspace repos and their paths
pn workspace workforest add <branch>              Create a coordinated workforest set on <branch> (all repos)
pn workspace workforest add <branch> <sha>        Same, starting from <commit-ish>
pn workspace workforest add <branch> --repos a,b  Create a SUBSET set with only the named repo keys
pn workspace workforest add <branch> --no-hooks   Same, but skip every member's post-clone hooks (cheap throwaway set)
pn workspace workforest add-repo <branch> <repo>     Add one repo to an existing set's membership
pn workspace workforest remove-repo <branch> <repo>  Remove one repo from a set (alias: rm-repo; --force); does NOT delete the branch
pn workspace workforest list               List existing workforest sets
pn workspace workforest remove <branch>    Remove a set (alias: rm); does NOT delete the branch
pn workspace workforest prune              Prune stale git worktree admin entries across all repos
```

All subcommands accept `--terminal <name>` to override `workspace.terminal`.

## Reading what an apply or build printed (post-apply verification)

An agent MUST NOT run `pn workspace apply`, and the operator's terminal scrollback is not readable.
Every apply that rebuilds, and every `pn workspace build`, retains its full combined output instead,
readable without privilege:

```bash
# newest apply; check the trailer (ended_at, exit_status, result) before trusting a grep
f="${XDG_STATE_HOME:-$HOME/.local/state}/pn/apply-logs/latest"
sed -n '/^--== pn apply end ==--$/,$p' "$f"
grep -n 'the line the verify bead names' "$f"

# newest build: the same directory, `latest-build`, and a `pn build` marker
b="${XDG_STATE_HOME:-$HOME/.local/state}/pn/apply-logs/latest-build"
sed -n '/^--== pn build end ==--$/,$p' "$b"
```

Files are `apply-<UTC start>-<pid>.log` and `build-<UTC start>-<pid>.log`; `latest` is ALWAYS the
newest apply log (builds never move it) and `latest-build` the newest build log. The newest 30 of
EACH verb are kept, so a burst of builds never evicts apply logs. Each carries a header (`started_at`,
`terminal`, `command`, `log_format`, `trace_id`, `rebuild_reason`, `max_jobs`, `cores`), the per-repo
applied refs (apply only), the output, then a trailer: `ended_at` / `exit_status` / `result`, then
the phase times and plan below. A log with no `--== pn apply end ==--` (or `--== pn build end ==--`)
trailer is a run that was killed: incomplete, never success. A no-op apply (nothing changed) writes
no log, so "no new log" means no rebuild happened.

The trailer also carries a `disk:` line (format 3: free bytes before, minimum during, after, the required figure, allowance source and verdict) when the disk guard ran.

Format version: a header line `log_format: 3` marks the current format. A log WITHOUT that line is
version 1 (written before pg2-sdbhh4.14) and keeps every key it had (`started_at`, `terminal`,
`command`, `exit_status`, `result`, ...); the version-2 keys are simply absent, so a reader MUST treat
a missing key as unknown rather than as an error.

Trailer phase times, in seconds, one `key: value` line each, never inside the output section:
`prelude_seconds` (start of the verb until the nix build command started: skip gate, lock wait, ref
capture), `sudo_auth_seconds` (apply only: the up-front sudo prompt), `build_seconds` (the nix build),
`activate_seconds` (apply only: set-profile plus activate), `post_steps_seconds` (apply only: nvd diff, fsmonitor restart, markApplied). A phase
the run never reached has no line. `plan: builds=N fetches=M download_mib=X` records the plan nix
printed. Post-HOOK time is NOT in the trailer (hooks run after the trailer is written): read it from
the `pn.hook` spans (`pn.hook.when`, `pn.hook.name`) in the trace named by `trace_id`.

Full description: `modules/pn/README.md`, section "pn workspace apply: the apply log".

## `pn workspace update` / `upgrade` — worktree-isolated default, local-only

`pn workspace update` (and the update phase of `upgrade`) **runs in worktree isolation by
default**. For each repo in topological order it creates an ephemeral worktree + branch off local
`main`, relocks there (per `--scope`; `full`, the default, runs `./update-locks.sh` and then one
`nix flake update --refresh` over every input), rebases (onto local `main`, then onto `origin/main`),
fast-forwards the primary `main`, and removes the worktree on success. The canonical clones and
their `main` branches stay free during the long relock; `main` is only touched by a fast
fast-forward at the end.

**It does not push, and it does no workspace-sibling propagation.** Both moved to
`pn workspace push` (ADR 0023, which amends ADR 0009 on this point). A repo that happens to be
checked out in the workspace is treated exactly like one that is not: every input, sibling or
otherwise, is relocked from its declared remote. If you need the published state to change, or
sibling locks to converge across repos, run `pn workspace push` — `update` alone cannot do either.

Key points for agents:

- **Dirty-repo behavior differs by mode.** The default worktree flow does _not_ skip a dirty repo
  upfront — the worktree isolates the primary. A dirty `main` _checkout_ is now **autostashed**
  around the fast-forward (the ff is attempted first; on collision the tracked changes are stashed,
  the ff retried, then the stash re-applied). It only defers if the autostash push fails, the ff is
  genuinely not fast-forwardable (remote advanced/diverged), or the autostash pop conflicts — in
  which case the worktree + branch are left for inspection and the run continues to the next repo.
  `--in-place` retains the old behavior, including the upfront dirty-repo skip.

- **`--in-place` escape hatch.** `pn workspace update --in-place` (and
  `pn workspace upgrade --in-place`) runs the original direct-on-`main` flow. Use it when the
  worktree machinery itself is broken, when relocking inside a coordinated workforest set, or when
  you explicitly want the in-place behavior.

- **`--scope` chooses how much is relocked** (ADR 0045). The CLI defaults to `full`; the
  `/pn-workspace-update` skill and `pnwf update-relock` default to `flake`. All three are
  **local-only** and compose with `--in-place`.
  - `siblings` relocks ONLY the `phillipgreenii-*` workspace-sibling flake inputs (the
    `nix flake update --refresh <sibling-alias>` propagation pass) and **skips each repo's
    `update-locks.sh`**, so `nixpkgs` and other third-party inputs are untouched. That is enough to
    clear `pn workspace doctor`'s `flake-lock-fresh` findings (that check compares against the
    target's remote head), and it is exactly what `doctor --fix` runs for them. `--siblings-only` is
    a permanent alias for `--scope siblings`; combining it with another explicit `--scope` exits 2.
  - `flake` runs one `nix flake update --refresh` over EVERY input (siblings, nixpkgs, third-party)
    and **skips `update-locks.sh`**, so the Go/uv/npm/nvfetcher/Homebrew/action-pin locks are
    untouched.
  - `full` runs `./update-locks.sh` and then the same all-inputs relock. If that trailing relock
    fails after one retry, the repo still integrates its `update-locks.sh` commits and the run
    prints a `⚠` warning (`relock_failed` in `events.jsonl`); `flake` fails the repo instead.
  - `siblings` and `flake` need no `UL_LIB_DIR` (no nix resolver), so they work headless; only
    `full` resolves it. Caveats: only inputs that **track a branch** move (a sibling pinned to an
    explicit `?rev=` will not), and a lock can only pin a published rev, so converging onto a sibling
    rev that exists only locally is `pn workspace push`'s job.
  - Afterwards, `pn workspace explain` reports where the time went.

- **Inside a coordinated workforest set, `update` requires `--in-place`.** Running bare
  `pn workspace update` from inside a set is an error. Use `pn workspace update --in-place`,
  which relocks the set's worktrees in place and preserves the set's P1 invariant.

- **Concurrent runs are not coordinated.** Two simultaneous `pn workspace update` invocations in
  the same workspace get **distinct** branch names (the `pn-update/<run-ts>` stamp is a sub-second
  timestamp + PID), so they do not collide at `git worktree add`. They are still unsafe to run
  together: both fast-forward the same local `main`, so the second run to reach a given repo finds
  `main` already advanced, is not fast-forwardable, and defers that repo. Run updates serially.

### Resuming a left-behind worktree

If a step fails, the repo's worktree and branch are left at
`<root>/.workforests/.pn-update/<repo>-<run-ts>` on branch `pn-update/<run-ts>`. The run summary
names the failed step, the git error, and a recovery hint.

To clean up (discard):

```bash
git worktree remove --force <root>/.workforests/.pn-update/<repo>-<run-ts>
git -C <root>/<repo> branch -D pn-update/<run-ts>
# or prune all stale update worktrees at once:
pn workspace workforest prune
git -C <root>/<repo> branch -D pn-update/<run-ts>
```

> Scope note: this cleanup is for `pn workspace update`'s own left-behind worktree. A canonical found off-primary/dirty _outside_ this flow is a Tier R / R-3 stop-and-report — see [Asymmetric-defer recovery](#asymmetric-defer-recovery) below.

### Asymmetric-defer recovery

This is `pn workspace update`'s **own** documented recovery step for one specific, bounded
failure mode of its worktree-isolated flow — not a general technique for handling an
off-`main`/dirty canonical elsewhere. Outside this pn-update flow, an agent that finds the
canonical unexpectedly off its primary branch or dirty MUST stop and report (Tier R / R-3) — not
reset, re-checkout, stash, or otherwise work around it.

If a defer occurs _after_ the push (remote `main` already advanced, local `main` still behind),
`pn workspace update`'s run summary calls out that this recovery applies — **reset** local main
to the remote — do NOT merge:

```bash
# main IS checked out:
git -C <root>/<repo> reset --hard origin/main

# main is NOT checked out (on another branch):
git -C <root>/<repo> branch -f main origin/main
```

Run the matching command above only in response to the run summary reporting this specific
state — it is `pn workspace update`'s prescribed recovery for its own asymmetric-defer failure
mode, not a general fix for an off-branch/dirty canonical.

Full details: `docs/worktrees.md` (section "per-repo ephemeral update worktrees — the update default")
and ADR 0009 (`docs/adr/0009-pn-workspace-update-worktree-isolation.md`) in the `phillipg-nix-repo-base` repo.

## Environment Variables

Every config-path read in pn goes through an environment variable (with a sensible default) or is computed under `PN_WORKSPACE_ROOT`. This makes it safe to run concurrent smoke-test scenarios in isolated temp directories using `t.Setenv`.

| Variable                      | Default                                             | What it controls                                                                                                                                                                                                                                                                                                                                                                              |
| ----------------------------- | --------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `PN_WORKSPACE_ROOT`           | nearest ancestor dir containing `pn-workspace.toml` | Workspace root. All workspace files (`pn-workspace.toml`, `pn-workspace.lock.json`) and per-repo subdirectories are resolved relative to this root.                                                                                                                                                                                                                                           |
| `PN_WORKSPACE_OVERRIDE_PATHS` | (empty)                                             | Comma-separated `name=path` pairs, parsed by `workspace.ParseOverridePaths`. **Not wired into any CLI command as of this writing** — `build`/`apply`/`info` never read it and there is no `--override-path` flag; its only callers repo-wide are `modules/pn`'s own Go unit tests (fixture-path injection). Setting it has **no effect** on `pn workspace build/apply/info` (bead pg2-9ova0). |
| `XDG_STATE_HOME`              | `~/.local/state`                                    | Parent directory for the apply-cache state (`zn-self-upgrade/apply/applied-hash/`). Override in tests to isolate state from the real user state dir.                                                                                                                                                                                                                                          |
| `NO_COLOR`                    | (unset)                                             | When set to any non-empty value, disables ANSI color codes in `pn workspace tree` output.                                                                                                                                                                                                                                                                                                     |

### Workspace root resolution order

`pn workspace` subcommands resolve the workspace root using this priority:

1. `--root <dir>` flag (not exposed on every subcommand, but honored by `openWorkspaceRoot`).
2. `PN_WORKSPACE_ROOT` environment variable.
3. Walk upward from the current working directory until a directory containing `pn-workspace.toml` is found.

Once resolved, `pn` exports the root as both `PN_WORKSPACE_ROOT` and `WORKSPACE_ROOT` into every subprocess it spawns (hooks, `update-locks.sh`, etc.).

**Caveat for coordinated workforest sets:** if `PN_WORKSPACE_ROOT` is already exported pointing at the _canonical_ workspace root, it defeats the cd-into-set model — `pn` reads it first (step 2) and resolves the primary workspace instead of the set. When working inside a set, set it **explicitly** to the set directory (preferred — a bare `unset` does not survive across separate tool calls; `pnwf resolve` prints the value), or `unset` it within a single shell. See [Coordinated Workforest Sets](#coordinated-workforest-sets) below.

## Coordinated Workforest Sets

A **coordinated workforest set** is a directory that acts as a complete, self-contained workspace whose repos are git worktrees — all on the same feature branch. It lets an agent work a cross-repo feature in isolation without touching the canonical checkouts.

### `bd` works from a set — no canonical-root restriction

`bd` (beads) resolves its database by filesystem walk-up and then git-common-dir discovery — both work from inside a set's per-repo worktrees, not only from a canonical checkout. There is **no** "run `bd` only from the canonical root" restriction: `bd` commands behave the same whether run from `<canonical_root>/<repo>` or from `.workforests/<branch>/<repo>`.

### How a set is laid out

```text
<canonical_root>/.workforests/<branch>/    # location set by workforests_dir (default .workforests)
├── pn-workspace.toml                    # copied from canonical
├── pn-workspace.lock.json               # copied from canonical
├── phillipg-nix-repo-base/              # git worktree @ <branch>
├── phillipgreenii-nix-support-apps/     # git worktree @ <branch>
└── …                                    # one worktree per repo in the config
```

By default a set contains **every** repo listed in `pn-workspace.toml`. Pass `--repos <keys>` to `pn workspace workforest add` to create a **subset** set holding only the named repo keys; the set's own `pn-workspace.toml` records that membership (the canonical config is untouched). A workspace dependency excluded from the subset resolves against its locked flake input rather than a set-internal `--override-input`, and a notice names each such consumer→dependency edge. Use `add-repo` / `remove-repo` to change a live set's membership after creation. Directory names match the `[repos.<key>]` map keys exactly.

### The cd-into-set workflow

```bash
# From the canonical workspace root:
pn workspace workforest add my-feature          # create the set; all repos on my-feature
cd .workforests/my-feature                      # enter the set
# Pin PN_WORKSPACE_ROOT explicitly to the set dir. Prefer this over `unset`: a bare
# unset does not survive across separate tool/shell invocations, and a stale exported
# value silently redirects pn to the canonical workspace. `pnwf resolve` prints it.
export PN_WORKSPACE_ROOT="$PWD"

# All normal pn workspace verbs now operate on the set's worktrees:
pn workspace status
pn workspace build
pn workspace rebase main                      # rebase each worktree's branch onto local main
pn workspace push --set-upstream              # publish my-feature to origin for the first time
pn workspace update --in-place                # relock inside the set (bare `update` is refused in a set)
```

The set is itself an ordinary workspace root. `pn workspace` verbs "just work" because upward search finds the set's own `pn-workspace.toml` and all repo paths resolve to `{set}/{repo}`. No command-specific worktree logic exists — the verbs are unchanged.

### `pn workspace workforest` commands

| Command                                               | What it does                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| ----------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `pn workspace workforest add <branch> [<commit-ish>]` | Create a set under `workforests_dir/<branch>`. Pre-flights: every repo must exist on disk; set dir must not exist; `<branch>` must not be checked out in any other worktree. If `<branch>` does not exist it is created from `<commit-ish>` (default: canonical `HEAD`), mirroring `git worktree add`. Add `--repos <keys>` (comma-separated or repeated) to create a **subset** set with only the named repos; excluded workspace deps resolve against their locked flake input (a notice names each consumer→dependency edge). Add `--no-hooks` to skip every member's post-clone hooks (no per-member hook-bundle install; otherwise identical), for a cheap throwaway set. |
| `pn workspace workforest add-repo <branch> <repo>`    | Add a single repo to an existing set, recording it in the set's own `pn-workspace.toml`. Use to grow a subset set after creation.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `pn workspace workforest remove-repo <branch> <repo>` | Remove a single repo from a set (alias: `rm-repo`; `--force` for dirty/locked). Updates the set's membership. **Does NOT delete the branch.**                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `pn workspace workforest list`                        | List existing sets under `workforests_dir`.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| `pn workspace workforest remove <branch>`             | Remove all worktrees in the set and delete the set directory. Alias: `rm`. Mirrors `git worktree remove`: refuses dirty/locked worktrees unless `--force`. **Does NOT delete the branch.**                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `pn workspace workforest prune`                       | Run `git worktree prune` in every canonical repo, clearing stale `.git/worktrees` admin entries left when a set was deleted manually or a partial `add` failed.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |

### `rebase [branch]` and `push --set-upstream`

These two enhancements are the natural workflow companions for a fresh set:

- **`pn workspace rebase`** (no arg) — unchanged: fetches and runs `git pull --rebase --autostash` onto each repo's remote tracking branch. Skipped for repos with no upstream (a freshly `-b`-created branch has none yet).
- **`pn workspace rebase <branch>`** — rebase each repo's current branch onto the given local ref. No fetch. Any git ref works (`main`, `origin/main`, another worktree's branch). Repos where the ref does not resolve are skipped with a notice. Use `pn workspace rebase main` to sync a set's feature branches onto local `main`.
- **`pn workspace push --set-upstream`** (or `-u`) — for repos that have no upstream yet, runs `git push -u origin <current-branch>`. Without the flag, repos with no upstream are silently skipped. This is the explicit one-time step to publish a fresh set's branches; afterwards plain `push`/`rebase`/`update` track normally.

### Landing a set onto `main` — use the `land-workforest` skill

To land a coordinated set, use the **`land-workforest` skill** (the LAND stage of the
workforest work-cycle). It is the single, sanctioned local-landing path — a thin cross-repo
orchestrator that runs `pnwf land-plan`, then invokes the **`integrate-branch` skill** per
repo in dependency (topological) order, stopping at the first blocked repo. Invoke it (via
the Skill tool) from inside the set; do **not** hand-run a `pn workspace rebase main` +
per-repo `integrate-branch` loop here (that logic now lives once, in `land-workforest`).

`pn workspace` has **no** local merge/integrate verb (pg2-fdx0) and grows none: a Go binary
cannot invoke the `integrate-branch` skill R-9 designates as the single integration entry
point, and would be strategy-blind. `integrate-branch` decides each repo's method itself
(declared git config, inferred signals, or asking) — most `pn` repos resolve to
`ff-merge-to-main` and land with nothing pushed; a repo that resolves to `pull-request`
instead pushes and opens/updates a PR (its worktree/branch stay), which `land-workforest`
surfaces as a stop-and-report before any consumer.

The cross-repo obligations `land-workforest` enforces (and this skill therefore does not
restate): land in topo order and never land a repo ahead of a dependency it consumes;
stop-and-report immediately on a blocked repo and do not continue to later repos; and remove
the set only once every repo has landed and is clean. After landing, tear the set down with
the **`cleanup-workforest` skill** (`integrate-branch`'s `ff-merge-to-main` handler already
removes each landed repo's own worktree + branch; cleanup clears whatever scaffolding
remains and preserves any un-landed / `pull-request` repo).

### `PN_WORKSPACE_ROOT` must point at the set (prefer the explicit form)

Because `PN_WORKSPACE_ROOT` is checked before the upward walk, a shell session that already has it pointing at the canonical root will silently operate on the primary workspace rather than the set. Rule:

- **Set it explicitly to the set directory** (preferred): `export PN_WORKSPACE_ROOT=/path/to/.workforests/my-feature`. A bare `unset` does **not** survive across separate tool/shell invocations, so the explicit export is the durable choice; `pnwf resolve` prints the exact value (`pn_workspace_root`) to use.
- **Or unset it** (single-shell only): `unset PN_WORKSPACE_ROOT` — the upward walk from `{set}` then finds the set's own `pn-workspace.toml`, but only within that one shell.

Never run `pn workspace` verbs from inside a set while `PN_WORKSPACE_ROOT` points at the canonical root.

### `WORKSPACE_ROOT` and `update-locks.sh`

After resolving the root, `pn` force-exports `PN_WORKSPACE_ROOT` and `WORKSPACE_ROOT` (set to the resolved root) into every subprocess it spawns. However, `update-locks.sh` **recomputes** `WORKSPACE_ROOT` from its own `SCRIPT_DIR/..` at startup (`WORKSPACE_ROOT="${SCRIPT_DIR}/.."`) — it does not use `pn`'s exported value. This is correct because `pn` invokes `update-locks.sh` with its working directory set to `{set}/{repo}`, so `SCRIPT_DIR` resolves into the set and `SCRIPT_DIR/..` is the set root.

**Consequence for hook and script authors:** do not hard-code or rely on `PN_WORKSPACE_ROOT`/`WORKSPACE_ROOT` being stable if you recompute the workspace root from `SCRIPT_DIR`. Ensure your script's `SCRIPT_DIR` is inside the set (i.e. workspace-relative, not an absolute canonical path) so the recomputed root stays within the set.

### Absolute paths in hooks — stay workspace-relative

Hooks copied into the set (`{set}/pn-workspace.toml` carries the hook config; the hook scripts live under `{set}/{repo}`) fire with set-root semantics. A hook that builds paths as `{root}/{repo}` (where `root` is resolved from cwd or `PN_WORKSPACE_ROOT`) stays within the set and respects P1. A hook that **hard-codes an absolute canonical path** (e.g. `/Users/me/workspace/phillipg-nix-repo-base/...`) escapes the set and may violate P1.

**Rule:** hooks must use workspace-relative path construction, not hard-coded absolute canonical paths.

### P1 — the primary checkouts are never modified

**P1 guarantee:** no `pn workspace` verb run from inside a set modifies the canonical (primary) checkouts' working state. Specifically, for every canonical checkout `{canonical_root}/{repo}`: its `HEAD`, checked-out branch, index, and working-tree files are unchanged, and no entry is added to its HEAD/branch reflog.

This holds **structurally**: when `pn` is rooted at a set, every repo path it constructs is `{set}/{repo}`. The canonical path `{canonical_root}/{repo}` is never produced — no verb can address what it never constructs.

**Deliberate carve-out:** `update`/`rebase` run `git fetch`/`git pull` on the set's worktrees, which updates **shared** remote-tracking refs (`refs/remotes/origin/*`) and `FETCH_HEAD`. These are observable from the canonical checkout but never alter its working tree, index, HEAD, or checked-out branch. New commits and branches created in the set land in the shared object store (expected — that is the feature work). P1 protects the primary's **working state**, not the shared object store.

**Practical meaning for agents:** you can work a cross-repo feature branch in full isolation. Running `build`, `update`, `rebase`, `push`, `format`, `flake-check`, and all other verbs from inside the set will not disturb what is checked out in the primary workspace.
