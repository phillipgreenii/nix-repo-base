# ADR-0049: Tool modules use phillipgreenii.programs.<tool>

**Date:** 2026-12-27
**Status:** Accepted
**Deciders:** Phillip Green II (rulings 2026-12-24: "3, but make sure the aliases are short lived"
and "i would prefer to fix everything unless there is a very strong reason not to"; written by Claude)

## Context

The tool modules of this repo declared their options at `phillipgreenii.<tool>` (`pn`, `pg-hooks`,
`pg-go-mutate`, `pg-go-mutate-tui`, `pg-test-runner`, `gogate`, `pjira`, `pg-tempo-search`,
`pg-nix-shim`), while the capability framework, the Claude plugin `requires` gate and the feature
enable logic only understand `phillipgreenii.programs.<f>`. The split forced `pn`, `pg-hooks` and
`pg-go-mutate` to be listed with an owner of `-` in the agent-support binary owners, and `pn` needed
a hand-written capability. No decision justified the split; it was historical.

## Decision

1. **Convention.** A tool module declares its options at `phillipgreenii.programs.<tool>`. A
   nix-darwin (system scope) module declares them at `phillipgreenii.system.programs.<tool>`; the
   precedent is the status bar option in nix-personal. The `pg-nix-shim` darwin module therefore
   moves to `phillipgreenii.system.programs.pg-nix-shim`, while its home-manager module moves to
   `phillipgreenii.programs.pg-nix-shim`. Out of scope, because they are not tools:
   `observability`, `install-metadata`, `identity`, `groups`, `beads.*`, `services.*`, `pre-commit`,
   `devshell`, `alertContract`, `alertHostSleep` and `src`.
2. **Per-leaf aliases.** The old paths stay as aliases built by `lib/legacy-alias.nix`, called inside
   each tool's own module. It returns one `lib.mkAliasOptionModule` per leaf option, plus one warning
   module that fires when any old leaf is defined: "`<old path>` is deprecated; use `<new path>`;
   scheduled for removal on or after 2027-01-23 (the date may be postponed)". The leaf lists are
   static data in `lib/legacy-alias-leaves.nix` because `imports` cannot depend on options. Removed
   options (`telemetry.endpoint`, `rootEndpoint`) are listed too, so an old-path user gets the
   removal message at the new path instead of "option does not exist".
3. **Why not a whole-tree alias.** An alias of the whole `phillipgreenii.pn` subtree breaks
   priorities: nix-agent-support sets `phillipgreenii.pn.enable = lib.mkDefault true`, and a
   tree-level alias would not carry `mkDefault` through. Per-leaf aliases keep priorities, nested
   assignment, `mkIf`/`mkMerge` and self-referencing defaults working.
4. **Single-module consumers.** A rename onto an undeclared target fails the whole evaluation, and
   consumers import some tool modules on their own (homelab imports `pg-test-runner`,
   `pg-go-mutate` and `pg-hooks` individually; nix-agent-support imports only `pn`). A shared alias
   table in one module would break them, so each tool's module carries its own aliases.
5. **Ordering.** An old-path consumer on a new pin works through the aliases. A new-path consumer on
   an old repo-base pin fails at evaluation (the option does not exist), so each consumer migration
   needs this change landed and a pin bump the operator runs.
6. **Expiry is not self-enforcing.** Nix cannot read the clock, so nothing fails on 2027-01-23. The
   warning text and the work item that removes the aliases are the only enforcement, and the date
   may be postponed. There is deliberately no date-triggered test.

## Consequences

- `tests/legacy-option-aliases.nix` evaluates every moved module alone and checks the aliases, the
  single warning, priorities, differing and merging values, drift of the leaf lists against the
  module options, and the removal messages. `checks.<system>.legacy-option-paths-confined` fails when
  an old path string appears outside the alias helper, its tests and the historical docs.
- The historical ADRs 0028 and 0030 and `docs/superpowers/*` keep the old paths as written.
- Removal means deleting the `imports` line in each module, `lib/legacy-alias.nix`,
  `lib/legacy-alias-leaves.nix` and the two checks.
