package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"time"

	"github.com/spf13/cobra"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/eventlog"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetrycfg"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/trust"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/workspace"
)

func addWorkspaceCmd(parent *cobra.Command) {
	// terminalFlag holds the --terminal value shared across all subcommands.
	var terminalFlag string

	ws := &cobra.Command{
		Use:   "workspace",
		Short: "Operate on the pn workspace",
		Long: `Operate on the pn workspace.

All subcommands resolve the workspace root using this order:
  1. PN_WORKSPACE_ROOT environment variable
  2. Walk upward from cwd until pn-workspace.toml is found

Once resolved, PN_WORKSPACE_ROOT and WORKSPACE_ROOT are exported into
every subprocess pn spawns (hooks, update-locks.sh, etc.).

A workspace that declares [[hooks]] must be trusted once with
'pn workspace allow' before those hooks will execute; editing
pn-workspace.toml re-blocks until re-allowed. See ADR-0019.

Environment variables:
  PN_WORKSPACE_ROOT          Override workspace root (path to dir with pn-workspace.toml)
  XDG_STATE_HOME             Override the apply-cache state parent dir (default ~/.local/state)
  NO_COLOR                   Disable ANSI colour codes in tree output
  (telemetry is ON via --otel-spool-dir or ~/.config/pn/telemetry.toml enabled = true)
  OTEL_SDK_DISABLED          true forces telemetry off (pn and pg-nix-log-wrapped)
  PG_NIX_LOG_DISABLE         1 forces telemetry off; pg-nix-log-wrapped then execs CMD unmodified
  PG_NIX_LOG_DEBUG           1 makes pg-nix-log-wrapped print diagnostics to stderr
  PN_TRACE_HINT              1 prints "trace: <trace_id>" to stderr at the end of a run
                             (also printed under -v/--verbose; stdout is never changed)
  PG_TEMPO_URL               Tempo base URL for 'pn workspace explain' (default http://127.0.0.1:3200)

Telemetry is optional: when off pn behaves exactly as without it. See
'pn --help' for the escape-hatch table and ADR-0028.`,
	}
	// --terminal is a persistent flag inherited by all subcommands.
	ws.PersistentFlags().StringVar(&terminalFlag, "terminal", "", "override the terminal repo (the flake build/apply targets)")

	ws.AddCommand(workspaceStatusCmd(&terminalFlag))
	ws.AddCommand(workspaceInitCmd(&terminalFlag))
	ws.AddCommand(workspaceCloneCmd(&terminalFlag))
	ws.AddCommand(workspaceLockCmd(&terminalFlag))
	ws.AddCommand(workspaceBuildCmd(&terminalFlag))
	ws.AddCommand(workspaceApplyCmd(&terminalFlag))
	ws.AddCommand(workspaceFlakeCheckCmd(&terminalFlag))
	ws.AddCommand(workspacePreCommitCheckCmd(&terminalFlag))
	ws.AddCommand(workspacePushCmd(&terminalFlag))
	ws.AddCommand(workspaceRebaseCmd(&terminalFlag))
	ws.AddCommand(workspaceFormatCmd(&terminalFlag))
	ws.AddCommand(workspaceTreeCmd(&terminalFlag))
	ws.AddCommand(workspaceUpdateCmd(&terminalFlag))
	ws.AddCommand(workspaceUpgradeCmd(&terminalFlag))
	ws.AddCommand(workspaceDiscoverCmd(&terminalFlag))
	ws.AddCommand(workspaceInfoCmd(&terminalFlag))
	ws.AddCommand(workspaceDoctorCmd(&terminalFlag))
	ws.AddCommand(workspaceExplainCmd())
	ws.AddCommand(workspaceNixCmd())
	ws.AddCommand(workspaceWorkforestCmd())
	ws.AddCommand(workspaceAllowCmd())
	ws.AddCommand(workspaceDenyCmd())
	ws.AddCommand(workspaceRemovedInstallHooksCmd())
	parent.AddCommand(ws)
}

// workspaceRemovedInstallHooksCmd is a hidden stub for the removed
// `install-hooks` / `sync-hooks` subcommands (superseded by event hooks in
// ADR-0019). Without it, cobra treats these muscle-memory / CI invocations as an
// unknown subcommand, prints the group help, and exits 0 — a silent no-op that
// would re-open the stale-gate bug. The stub fails loudly and points at the
// replacement (bd pg2-lbsi).
func workspaceRemovedInstallHooksCmd() *cobra.Command {
	return &cobra.Command{
		Use:     "install-hooks",
		Aliases: []string{"sync-hooks"},
		Short:   "(removed) superseded by per-repo event hooks — see ADR-0019",
		Hidden:  true,
		RunE: func(_ *cobra.Command, _ []string) error {
			return fmt.Errorf(
				"`pn workspace install-hooks` (and `sync-hooks`) was removed: hook resync is now a per-repo event hook. " +
					"Add to pn-workspace.toml, e.g. [[repos.<key>.hooks]] when=['post-clone','post-rebase','post-update'] " +
					"run=['{nix_run install-pre-commit-hooks}']; it fires automatically on those commands and installs the repo's " +
					"per-clone hook bundle. See ADR-0019, ADR-0032 and docs/hooks.md",
			)
		},
	}
}

// openWorkspace opens the workspace by walking up from cwd (or PN_WORKSPACE_ROOT).
// It is a variable so that tests can replace it with a stub that returns a
// controlled *workspace.Workspace without touching the file system or spawning
// real subprocesses. Production code must never reassign it.
var openWorkspace = func() (*workspace.Workspace, error) { return openWorkspaceRoot("") }

// openWorkspaceRoot opens the workspace rooted via resolveWorkspaceRoot(rootFlag).
// It also exports the resolved root as PN_WORKSPACE_ROOT and WORKSPACE_ROOT so
// every subprocess pn spawns (update-locks.sh, hooks, determine-ul-lib-dir, …)
// can locate the workspace without recomputing or guessing.
func openWorkspaceRoot(rootFlag string) (*workspace.Workspace, error) {
	root, err := resolveWorkspaceRoot(rootFlag)
	if err != nil {
		return nil, err
	}
	_ = os.Setenv("PN_WORKSPACE_ROOT", root)
	_ = os.Setenv("WORKSPACE_ROOT", root)
	w, err := workspace.Open(root, exec.NewRealRunner())
	if err != nil {
		return nil, err
	}
	w.EnableToolResolution()
	w.EnableDiskGuard(loadDiskGuardConfig())
	return w, nil
}

// resolveWorkspaceRoot resolves the workspace root: --root flag, then
// PN_WORKSPACE_ROOT, then the nearest ancestor of cwd containing pn-workspace.toml.
func resolveWorkspaceRoot(rootFlag string) (string, error) {
	check := func(dir string) (string, error) {
		abs, err := filepath.Abs(dir)
		if err != nil {
			return "", err
		}
		if !fileExists(filepath.Join(abs, workspace.ConfigFileName)) {
			return "", fmt.Errorf("no %s in %s", workspace.ConfigFileName, abs)
		}
		return abs, nil
	}
	if rootFlag != "" {
		return check(rootFlag)
	}
	if env := os.Getenv("PN_WORKSPACE_ROOT"); env != "" {
		return check(env)
	}
	dir, err := os.Getwd()
	if err != nil {
		return "", err
	}
	for {
		if fileExists(filepath.Join(dir, workspace.ConfigFileName)) {
			return dir, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", fmt.Errorf("no %s found in cwd or any ancestor", workspace.ConfigFileName)
		}
		dir = parent
	}
}

func fileExists(p string) bool {
	info, err := os.Stat(p)
	return err == nil && !info.IsDir()
}

func workspaceStatusCmd(terminal *string) *cobra.Command {
	return &cobra.Command{
		Use:   "status",
		Short: "Print git status across all workspace repos",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			return runWithHooks(ctx, w, "status", func() error {
				return w.Status(ctx, cmd.OutOrStdout(), cmd.ErrOrStderr(), workspace.StatusOptions{Terminal: *terminal})
			})
		},
	}
}

func workspaceInitCmd(terminal *string) *cobra.Command {
	var yes, noDetectHooks bool
	cmd := &cobra.Command{
		Use:   "init",
		Short: "Scan workspace root for git repos; reconcile into pn-workspace.toml (config-only; no clone, no lock write)",
		Long: `Scan the workspace root for git repos and reconcile them into pn-workspace.toml.

After the reconcile, init probes each cloned repo whose entry does not declare
{nix_run install-pre-commit-hooks} for an install-pre-commit-hooks flake output and
offers to add the per-repo event hook that opts the repo into having its hook bundle
installed and audited. With --yes every candidate is accepted; on a terminal each is
prompted (default No); otherwise nothing is written and one advisory names the
candidates. Writing re-serializes pn-workspace.toml, which drops hand-written comments.
Pass --no-detect-hooks to skip the probe.`,
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			return runWithHooks(ctx, w, "init", func() error {
				if err := w.Init(ctx, out, workspace.InitOptions{Terminal: *terminal}); err != nil {
					return err
				}
				if noDetectHooks {
					return nil
				}
				hopts := workspace.InitHooksOptions{Yes: yes}
				if !yes {
					hopts.Confirm = initHookConfirmer(cmd.InOrStdin())
				}
				_, err := w.DetectInstallHooks(ctx, out, hopts)
				return err
			})
		},
	}
	cmd.Flags().BoolVar(&yes, "yes", false, "Accept every detected install-pre-commit-hooks hook without prompting (required for non-interactive use)")
	cmd.Flags().BoolVar(&noDetectHooks, "no-detect-hooks", false, "Skip detecting repos that expose install-pre-commit-hooks")
	return cmd
}

// initHookConfirmer returns the per-repo y/N prompt for `workspace init` hook
// detection, or nil (advisory only) when stdin is not a real terminal.
func initHookConfirmer(in io.Reader) func(string) bool {
	if !isInteractive() {
		return nil
	}
	return func(string) bool { return readYes(in) }
}

// waitFlag is the value of --wait on build and apply: a duration, or no value to
// wait indefinitely (bead pg2-sdbhh4.11). The flag is optional-valued, so pflag
// takes its value only in the --wait=5m form; `--wait 5m` would leave 5m as a
// positional argument, which noWaitArgs rejects with a pointer to the = form.
type waitFlag struct{ d *time.Duration }

func (w waitFlag) String() string {
	if w.d == nil {
		return ""
	}
	switch *w.d {
	case workspace.WaitForever:
		return "forever"
	case 0:
		return ""
	}
	return w.d.String()
}

func (w waitFlag) Set(s string) error {
	d, err := workspace.ParseWait(s)
	if err != nil {
		return err
	}
	*w.d = d
	return nil
}

func (waitFlag) Type() string { return "duration" }

// addWaitFlag registers --wait[=<duration>] on cmd, storing into wait.
func addWaitFlag(cmd *cobra.Command, wait *time.Duration) {
	cmd.Flags().Var(waitFlag{d: wait}, "wait", "if another pn build/apply holds the lock, wait up to this long instead of failing at once (write --wait=5m: the value needs '='); a bare --wait waits indefinitely")
	cmd.Flags().Lookup("wait").NoOptDefVal = "forever"
}

// noWaitArgs rejects positional arguments. build and apply take none, and a
// space-separated `--wait 5m` would otherwise be silently read as a bare --wait
// (wait forever) plus an ignored argument.
func noWaitArgs(cmd *cobra.Command, args []string) error {
	if len(args) == 0 {
		return nil
	}
	return fmt.Errorf("unexpected argument %q: %s takes no arguments (an optional-value flag needs '=': write --wait=5m, not --wait 5m)", args[0], cmd.CommandPath())
}

func workspaceBuildCmd(terminal *string) *cobra.Command {
	var wait time.Duration
	var allowLowDisk bool
	cmd := &cobra.Command{
		Use:   "build",
		Short: "Build all workspace repos",
		Long: `Build the terminal flake without activating it.

Single-flight lock: a build holds the lock for this workspace root and terminal,
so two builds in one directory cannot overlap (builds in different workforest
sets do not conflict), and it fails while any pn workspace apply for the same
terminal and host runs, from any root. A refused run exits 75 and names the
holder. Pass --wait=<duration> (the value needs '=', e.g. --wait=5m) to wait up
to that long; a bare --wait waits indefinitely. flake-check is not covered.` + allowLowDiskHelp,
		Args: noWaitArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := requireTerminalForAllowLowDisk(allowLowDisk); err != nil {
				return err
			}
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			installDiskConfirm(cmd, w)
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			return runWithHooks(ctx, w, "build", func() error {
				return w.Build(ctx, out, workspace.BuildOptions{Terminal: *terminal, Wait: wait, AllowLowDisk: allowLowDisk})
			})
		},
	}
	addWaitFlag(cmd, &wait)
	cmd.Flags().BoolVar(&allowLowDisk, "allow-low-disk", false, allowLowDiskFlagHelp)
	return cmd
}

func workspaceApplyCmd(terminal *string) *cobra.Command {
	var allowLowDisk bool
	var force bool
	var wait time.Duration
	cmd := &cobra.Command{
		Use:   "apply",
		Short: "Apply nix configurations across workspace repos",
		Long: `Apply the terminal flake: build, switch and record the applied state.

Single-flight lock: an apply holds the host-wide apply lock (one per terminal
and host, taken from any workspace root) and its own root's build lock, so a
second apply, or a build in the same root, cannot overlap it, and a build in
another root (a workforest set) fails while it runs. A refused run exits 75 and
names the holder. Pass --wait=<duration> (the value needs '=', e.g. --wait=5m) to
wait up to that long; a bare --wait waits indefinitely. Post-hooks run after the
lock is released. flake-check is not covered.` + allowLowDiskHelp,
		Args: noWaitArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := requireTerminalForAllowLowDisk(allowLowDisk); err != nil {
				return err
			}
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			installDiskConfirm(cmd, w)
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			return runWithHooks(ctx, w, "apply", func() error {
				return w.Apply(ctx, out, workspace.ApplyOptions{Terminal: *terminal, Force: force, Wait: wait, AllowLowDisk: allowLowDisk})
			})
		},
	}
	cmd.Flags().BoolVar(&allowLowDisk, "allow-low-disk", false, allowLowDiskFlagHelp)
	cmd.Flags().BoolVar(&force, "force", false, "always rebuild, bypassing the skip-when-unchanged gate")
	addWaitFlag(cmd, &wait)
	return cmd
}

func workspaceFlakeCheckCmd(terminal *string) *cobra.Command {
	var noBuild, noIFD bool
	var rev, caller string
	cmd := &cobra.Command{
		Use:   "flake-check [--no-build [<repo-or-path>]]",
		Short: "Run nix flake check on each workspace repo (--no-build: the evaluation-only land check)",
		Long: `Run nix flake check on each workspace repo, against its LOCAL workspace siblings.

Every repo is checked in topological order with the --override-input arguments
that pin its workspace siblings to their local clones (the working tree, not the
committed HEAD), so no push and no relock is needed. A failure in one repo does
not stop the others; the command exits non-zero if any repo failed.

--no-build is the land check. It EVALUATES every repo and builds nothing:

  nix eval --no-write-lock-file --json <flake>#<set>.<system> \
    --apply 'set: builtins.mapAttrs (n: v: v.drvPath or null) set'

for checks, packages and devShells for this machine's system, with the same
sibling overrides, and never writes flake.lock. A set the flake does not provide
is skipped. On a darwin host a further, separate

  nix eval --no-write-lock-file --raw <flake>#darwinConfigurations.<host>.system.drvPath

evaluates the host's darwin system derivation (<host> is the short hostname),
only where the flake defines darwinConfigurations.<host>; it is skipped
otherwise, and a failure is reported as the failed set darwinConfigurations.
Other systems are not evaluated, and a pass proves evaluation only: nothing is
built or tested.

--no-build is NOT nix's own 'nix flake check --no-build'. nix runs that mode
read-only, so a source tree copied into the store during evaluation reads back
as "path '...' is not valid" unless the same copy is already there, and the
verdict then depends on store warmth. The drvPath evaluation is not read-only,
so source copies and import from derivation both work, and the verdict does not
depend on the store.

A failure is a failure: there is no retry and no inconclusive class. An
environmental problem (store busy, fetch failure, timeout) fails the check like a
real evaluation error does, and a sibling's uncommitted edits can fail it too.

Select ONE repo with a positional <repo-or-path>: a workspace repo key, or a path
to the repo or one of its git worktrees (a worktree path evaluates that worktree).
--rev <rev> evaluates that commit of the selected repo as a pure git+file ref
(untracked and uncommitted files are ignored) instead of its working tree.

Every --no-build run appends one JSON line per evaluated repo to
${XDG_STATE_HOME:-$HOME/.local/state}/pn/flake-check-no-build.jsonl (ts, repo,
caller, duration_s, outcome, nix_exit, failed_sets, first_error). --caller
labels the line: manual (default) or ff-1c. An unwritable state directory only
prints a warning. Exit 2 means a bad invocation (unknown repo, unresolvable
--rev), 10 means a check ran and reported failures, and 1 is any other
error (a generic, unplanned failure).

Without --no-build the command is a plain 'nix flake check' per repo, which
builds the checks.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			opts := workspace.FlakeCheckOptions{
				Terminal: *terminal, NoBuild: noBuild, Rev: rev, Caller: caller, NoIFD: noIFD,
			}
			if len(args) == 1 {
				opts.Repo = args[0]
			}
			w, err := openWorkspace()
			if err != nil {
				if noBuild {
					return ExitCodeError{Code: 2, Msg: err.Error()}
				}
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			errOut := cmd.ErrOrStderr()
			return runWithHooks(ctx, w, "flake-check", func() error {
				err := w.FlakeCheck(ctx, out, errOut, opts)
				var ue *workspace.UsageError
				if errors.As(err, &ue) {
					return ExitCodeError{Code: 2, Msg: ue.Msg}
				}
				return err
			})
		},
	}
	cmd.Flags().BoolVar(&noBuild, "no-build", false, "evaluate the derivation paths of checks, packages and devShells and build nothing (the land check)")
	cmd.Flags().StringVar(&rev, "rev", "", "with --no-build and one repo: evaluate this commit instead of the working tree")
	cmd.Flags().StringVar(&caller, "caller", "", "with --no-build: who runs the check, for the experiment log (manual or ff-1c)")
	cmd.Flags().BoolVar(&noIFD, "no-ifd", false, "with --no-build: pass --option allow-import-from-derivation false to nix")
	return cmd
}

func workspacePreCommitCheckCmd(terminal *string) *cobra.Command {
	return &cobra.Command{
		Use:   "pre-commit-check",
		Short: "Run pre-commit checks on each workspace repo",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			errOut := cmd.ErrOrStderr()
			return runWithHooks(ctx, w, "pre-commit-check", func() error {
				return w.PreCommitCheck(ctx, out, errOut, workspace.PreCommitCheckOptions{Terminal: *terminal})
			})
		},
	}
}

func workspacePushCmd(terminal *string) *cobra.Command {
	var setUpstream bool
	var remoteFlag string
	var noSiblings bool
	var noVerify bool
	cmd := &cobra.Command{
		Use:   "push",
		Short: "Publish each workspace repo: relock its workspace-sibling inputs, then git push",
		Long: `Publish each workspace repo.

For each repo in topological order (dependencies before consumers), pn relocks
that repo's workspace-sibling flake inputs against their upstreams' current
remote tips, commits any bump, and then pushes. Because dependencies are pushed
first, a consumer's relock resolves its upstreams' NEW tips — which is why the
push and the relock are interleaved rather than run as two passes: a consumer
can only ever lock a rev that is already on the remote. 'pn workspace update'
does neither half; it is local-only (ADR 0023).

Pass --no-siblings for a plain publish with no lock propagation. The relock ends
in a commit, so it refuses to run on a repo with uncommitted changes; commit or
stash them, or use --no-siblings. Inside a coordinated workforest set the relock
is skipped altogether (it is a canonical-clone operation) and push just publishes
the set's branches.

Pass --no-verify to pass --no-verify through to every 'git push' invocation,
skipping each repo's pre-push hook.

For repos that already have a configured upstream, runs plain 'git push'.
For repos with no upstream, the --set-upstream/-u flag is required; pn then
resolves the push remote via this convention chain (highest priority first):

  1. --remote <name>  Explicit override (applies to every repo).
  2. Single-remote    If the repo has exactly one remote, use it.
  3. branch.<branch>.pushRemote  Per-branch git config.
  4. remote.pushDefault (local)  Repo-local git config.
  5. remote.pushDefault (global) User-global git config.
  6. "origin"         If present among the repo's remotes.
  7. Per-repo error   Skips the repo; continues the push loop.

To configure a default push remote for a multi-remote repo:
  git -C <repo> config remote.pushDefault <name>`,
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			errOut := cmd.ErrOrStderr()
			return runWithHooks(ctx, w, "push", func() error {
				return w.Push(ctx, out, errOut, workspace.PushOptions{
					Terminal:    *terminal,
					SetUpstream: setUpstream,
					Remote:      remoteFlag,
					NoSiblings:  noSiblings,
					NoVerify:    noVerify,
				})
			})
		},
	}
	cmd.Flags().BoolVarP(&setUpstream, "set-upstream", "u", false, "push with -u <remote> <branch> for repos that have no upstream yet; remote is resolved via convention chain")
	cmd.Flags().StringVar(&remoteFlag, "remote", "", "override remote name for all repos when --set-upstream is set (skip repo if remote absent)")
	cmd.Flags().BoolVar(&noSiblings, "no-siblings", false, "push only: skip the workspace-sibling relock, publishing without propagating flake locks")
	cmd.Flags().BoolVar(&noVerify, "no-verify", false, "push only: pass --no-verify through to the underlying git push, skipping each repo's pre-push hook")
	return cmd
}

func workspaceRebaseCmd(terminal *string) *cobra.Command {
	return &cobra.Command{
		Use:   "rebase [branch]",
		Short: "Git rebase each workspace repo",
		Long: `Git rebase each workspace repo.

Without [branch]: fetches and runs 'git pull --rebase --autostash' in each
repo that has a configured upstream. Repos without an upstream are skipped.
A diverged branch (both ahead and behind) is still attempted. If that rebase
conflicts it is rolled back ('git rebase --abort'), nothing is rebased in that
repo, and the command stops with an error; repos earlier in dependency order
stay rebased. A rebase already in progress in a repo is never aborted: the
command stops with an error instead.

With [branch]: runs 'git rebase --autostash <branch>' in each repo using the
given local ref (branch name, remote-tracking ref, etc.). No fetch is
performed. Repos where the ref does not resolve are skipped with a notice.
Unlike the default form, a conflict here is NOT rolled back: the repo is left
mid-rebase for you to resolve.`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			errOut := cmd.ErrOrStderr()
			opts := workspace.RebaseOptions{Terminal: *terminal}
			if len(args) == 1 {
				opts.Onto = args[0]
			}
			return runWithHooks(ctx, w, "rebase", func() error {
				return w.Rebase(ctx, out, errOut, opts)
			})
		},
	}
}

func workspaceFormatCmd(terminal *string) *cobra.Command {
	return &cobra.Command{
		Use:   "format",
		Short: "Run `nix fmt` in each workspace repo",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			errOut := cmd.ErrOrStderr()
			return runWithHooks(ctx, w, "format", func() error {
				return w.Format(ctx, out, errOut, workspace.FormatOptions{Terminal: *terminal})
			})
		},
	}
}

func workspaceTreeCmd(terminal *string) *cobra.Command {
	return &cobra.Command{
		Use:   "tree",
		Short: "Print the workspace repo tree",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			return runWithHooks(ctx, w, "tree", func() error {
				return w.Tree(ctx, cmd.OutOrStdout(), workspace.TreeOptions{Terminal: *terminal})
			})
		},
	}
}

func workspaceUpdateCmd(terminal *string) *cobra.Command {
	var inPlace bool
	var siblingsOnly bool
	var scopeFlag string
	cmd := &cobra.Command{
		Use:   "update",
		Short: "Relock each workspace repo, local-only — never pushes (worktree-isolated; --in-place for direct-on-main; --scope picks how much is relocked)",
		Long: `Relock each workspace repo, local-only: nothing is ever pushed. Each repo is
updated in an ephemeral worktree and fast-forwarded onto its main (--in-place
updates the primary checkout directly).

--scope chooses how much is relocked:
  siblings  workspace-sibling flake inputs only; skips update-locks.sh
  flake     every flake input (siblings, nixpkgs, third-party); skips update-locks.sh,
            so Go/uv/npm/nvfetcher/Homebrew/action-pin locks are untouched
  full      ./update-locks.sh, then every flake input (default)
The CLI defaults to full; /pn-workspace-update and 'pnwf update-relock' default to flake.
Afterwards, 'pn workspace explain' reports where the time went.`,
		RunE: func(cmd *cobra.Command, args []string) error {
			// Validate the flags before anything else runs: no workspace is opened,
			// no event log is created and no pre-update hook fires on a usage error.
			scope := workspace.ScopeFull
			if cmd.Flags().Changed("scope") {
				if scopeFlag == "" {
					return ExitCodeError{Code: 2, Msg: `unknown scope "" (want siblings, flake or full)`}
				}
				s, err := workspace.ParseUpdateScope(scopeFlag)
				if err != nil {
					return ExitCodeError{Code: 2, Msg: err.Error()}
				}
				scope = s
			}
			if siblingsOnly {
				if cmd.Flags().Changed("scope") && scope != workspace.ScopeSiblings {
					return ExitCodeError{Code: 2, Msg: fmt.Sprintf("--siblings-only is an alias for --scope siblings and conflicts with --scope %s; pass one", scopeFlag)}
				}
				scope = workspace.ScopeSiblings
			}

			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()

			lw, err := eventlog.New(eventlog.DefaultPath())
			if err != nil {
				fmt.Fprintf(cmd.ErrOrStderr(), "pn: event log unavailable: %v\n", err)
			} else {
				defer func() { _ = lw.Close() }()
				lw.SetTraceID(telemetrycfg.RunStateFrom(ctx).TraceID())
			}

			return runWithHooks(ctx, w, "update", func() error {
				return w.Update(ctx, out, workspace.UpdateOptions{Terminal: *terminal, Log: lw, InPlace: inPlace, Scope: scope})
			})
		},
	}
	// A flag error (a trailing --scope with no value, an unknown flag) is a usage
	// error: exit 2, like the other validation failures above.
	cmd.SetFlagErrorFunc(func(_ *cobra.Command, err error) error {
		return ExitCodeError{Code: 2, Msg: err.Error()}
	})
	cmd.Flags().BoolVar(&inPlace, "in-place", false, "update each repo directly on its primary main instead of in an isolated worktree")
	cmd.Flags().StringVar(&scopeFlag, "scope", "full", "siblings, flake or full (see above)")
	cmd.Flags().BoolVar(&siblingsOnly, "siblings-only", false, "alias for --scope siblings")
	return cmd
}

func workspaceUpgradeCmd(terminal *string) *cobra.Command {
	var inPlace, allowLowDisk bool
	cmd := &cobra.Command{
		Use:   "upgrade",
		Short: "Update (--scope full) + apply each workspace repo",
		Long:  "Update (--scope full), then apply each workspace repo." + allowLowDiskHelp,
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := requireTerminalForAllowLowDisk(allowLowDisk); err != nil {
				return err
			}
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			installDiskConfirm(cmd, w)
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			return runWithHooks(ctx, w, "upgrade", func() error {
				return w.Upgrade(ctx, out, workspace.UpgradeOptions{Terminal: *terminal, InPlace: inPlace, AllowLowDisk: allowLowDisk})
			})
		},
	}
	cmd.Flags().BoolVar(&inPlace, "in-place", false, "update phase runs directly on primary main instead of in an isolated worktree")
	cmd.Flags().BoolVar(&allowLowDisk, "allow-low-disk", false, allowLowDiskFlagHelp)
	return cmd
}

func workspaceDiscoverCmd(terminal *string) *cobra.Command {
	return &cobra.Command{
		Use:   "discover",
		Short: "List workspace repos",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			repos, err := w.Discover(cmd.Context(), workspace.DiscoverOptions{Terminal: *terminal})
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			for _, r := range repos {
				fmt.Fprintf(out, "%s\t%s\t%s\n", r.Name, r.URL, r.Path)
			}
			return nil
		},
	}
}

func workspaceInfoCmd(_ *string) *cobra.Command {
	var infoJSON bool
	cmd := &cobra.Command{
		Use:   "info",
		Short: "Show the workspace identity and per-repo applied state",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			info, err := w.Info(cmd.Context())
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			if infoJSON {
				enc := json.NewEncoder(out)
				enc.SetIndent("", "  ")
				return enc.Encode(info)
			}
			fmt.Fprintf(out, "wsid:     %s\n", info.Wsid)
			fmt.Fprintf(out, "root:     %s\n", info.Root)
			fmt.Fprintf(out, "terminal: %s\n", info.Terminal)
			for _, r := range info.Repos {
				applied := r.AppliedRef
				if applied == "" {
					applied = "(none)"
				}
				dirty := ""
				if r.Dirty {
					dirty = " (dirty)"
				}
				// For a repo the terminal consumes as a flake input, the applied
				// column is only this checkout's HEAD at apply time; what the BUILT
				// system carries is the terminal's locked rev, which trails HEAD
				// until the commit is pushed and the terminal relocked (ADR 0025).
				// Print it alongside so a lone rev can never read as "this checkout
				// is what is applied".
				//
				// When the apply OVERRODE the input, though, the locked rev is NOT
				// what the build carries — nix read the local clone at eval-time HEAD
				// — so it is marked, or the annotation would mislead in the opposite
				// direction (bead pg2-14yqh).
				locked := ""
				if r.TerminalInput {
					rev := r.LockedRev
					if rev == "" {
						rev = "(unresolved)"
					}
					locked = "\tlocked " + rev
					if r.Overridden {
						locked += " (overridden: built from the local clone)"
					}
				}
				fmt.Fprintf(out, "  %s\t%s\t%s%s%s\n", r.Name, r.Path, applied, dirty, locked)
			}
			return nil
		},
	}
	cmd.Flags().BoolVar(&infoJSON, "json", false, "JSON output")
	return cmd
}

func workspaceDoctorCmd(terminal *string) *cobra.Command {
	var fix, dryRun, offline, jsonOut, strict bool
	cmd := &cobra.Command{
		Use:   "doctor",
		Short: "Audit (and optionally repair) workspace drift",
		RunE: func(cmd *cobra.Command, args []string) error {
			if dryRun && !fix {
				return fmt.Errorf("--dry-run requires --fix")
			}
			root, err := resolveWorkspaceRoot("")
			if err != nil {
				return err
			}
			_ = os.Setenv("PN_WORKSPACE_ROOT", root)
			_ = os.Setenv("WORKSPACE_ROOT", root)

			opts := workspace.DoctorOptions{
				Fix: fix, DryRun: dryRun, Offline: offline, JSON: jsonOut,
				Strict: strict, Terminal: *terminal,
			}
			if st := telemetrycfg.RunStateFrom(cmd.Context()); st != nil {
				res := st.Res
				opts.Telemetry = &res
				sp := telemetrycfg.ResolveSpool(telemetrycfg.Inputs{
					Flags: telemetrycfg.ScanArgs(os.Args[1:]), IsRoot: os.Geteuid() == 0,
				})
				opts.Spool = &sp
			}
			report, derr := workspace.Doctor(cmd.Context(), root, exec.NewRealRunner(), opts)
			if derr != nil {
				// doctor itself failed -> generic exit 1
				return derr
			}
			if rerr := workspace.RenderDoctor(cmd.OutOrStdout(), report, opts); rerr != nil {
				return rerr
			}
			if report.ExitCode(strict) != 0 {
				// Findings: the check ran and reported failures (exit 10);
				// the report is already rendered.
				return &workspace.CheckFailedError{}
			}
			return nil
		},
	}
	cmd.Flags().BoolVar(&fix, "fix", false, "apply safe fixes")
	cmd.Flags().BoolVar(&dryRun, "dry-run", false, "with --fix: print the fix plan, change nothing")
	cmd.Flags().BoolVar(&offline, "offline", false, "skip remote-dependent checks")
	cmd.Flags().BoolVar(&jsonOut, "json", false, "emit findings as JSON")
	// NOTE (bd tc-atsmj, GAP 3 ruling): --strict still never fails on a Skipped
	// finding (e.g. branch-synced's "remote comparison skipped[: <git's first
	// stderr line>]" / "remote rev unresolved") — that's deliberate, see workspace.DoctorReport.ExitCode's
	// doc comment. A pipeline that must distinguish "could not verify" from
	// "verified clean" cannot rely on the exit code (strict or not) and should
	// inspect `--json`'s Findings for `"Skipped": true` instead.
	cmd.Flags().BoolVar(&strict, "strict", false, "treat warnings as errors for the exit code")
	return cmd
}

func workspaceNixCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "nix [-- <nix args>]",
		Short: "Run nix with --override-input pinned to local workspace clones (uses the terminal, or the unique sink when none is set)",
		Long: `Run nix with --override-input pinned to local workspace clones.

nix runs with the WORKSPACE ROOT as its directory, not the directory pn was
invoked from, so a bare "." never names a worktree. To build or eval from a
single-repo git worktree, pass an explicit flake ref, for example:

  PG_NIX_LOG_ALLOW_UNMATCHED_OVERRIDE=1 pn workspace nix -- build --no-link \
    'git+file:///path/to/worktree#checks.<system>.<name>'

pn injects an override for every sibling repo; set
PG_NIX_LOG_ALLOW_UNMATCHED_OVERRIDE=1 so the ones the target flake lacks are
ignored. git+file ignores untracked files: git add new files first.`,
		DisableFlagParsing: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close() // not a hookable verb, so not covered by runWithHooks (bead pg2-oewgp)
			return w.NixCommand(cmd.Context(), cmd.OutOrStdout(), args)
		},
	}
}

func workspaceCloneCmd(terminal *string) *cobra.Command {
	cmd := &cobra.Command{
		Use:   "clone",
		Short: "Clone repos listed in pn-workspace.toml that are missing on disk",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			return runWithHooks(ctx, w, "clone", func() error {
				return w.Clone(ctx, out, workspace.CloneOptions{Terminal: *terminal})
			})
		},
	}
	return cmd
}

// workspaceWorkforestCmd returns the `pn workspace workforest` parent command with
// add/list/remove/prune subcommands. These are scaffolding-only commands and
// are NOT wired through runWithHooks (they are not hookable event commands).
func workspaceWorkforestCmd() *cobra.Command {
	wt := &cobra.Command{
		Use:   "workforest",
		Short: "Manage coordinated workforest sets",
	}
	wt.AddCommand(workspaceWorkforestAddCmd())
	wt.AddCommand(workspaceWorkforestAddRepoCmd())
	wt.AddCommand(workspaceWorkforestRemoveRepoCmd())
	wt.AddCommand(workspaceWorkforestListCmd())
	wt.AddCommand(workspaceWorkforestRemoveCmd())
	wt.AddCommand(workspaceWorkforestPruneCmd())
	return wt
}

func workspaceWorkforestAddCmd() *cobra.Command {
	var repos []string
	var noHooks bool
	cmd := &cobra.Command{
		Use:   "add <branch> [<commit-ish>]",
		Short: "Create a coordinated workforest set on <branch> (all repos, or a subset via --repos)",
		Long: `Create a coordinated workforest set on <branch>.

Without --repos the set contains every repo in pn-workspace.toml. With --repos
the set contains only the named subset; the set's own pn-workspace.toml records
that membership (the canonical config is untouched). A workspace dependency that
is excluded from the subset resolves against its locked flake input rather than a
set-internal override, and a notice names each such consumer->dependency edge.

By default each member's post-clone hooks run in its new worktree (typically the
per-repo "nix run .#install-pre-commit-hooks" installer). With --no-hooks no
member's post-clone hook runs, so a throwaway set is cheap; the worktrees,
branches and set config are otherwise identical. The set's repos then have no
private hook bundle until their install hook is run by hand.`,
		Args: cobra.RangeArgs(1, 2),
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			opts := workspace.WorkforestAddOptions{
				Branch:  args[0],
				Repos:   repos,
				NoHooks: noHooks,
			}
			if len(args) == 2 {
				opts.CommitIsh = args[1]
			}
			return w.WorkforestAdd(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), opts)
		},
	}
	cmd.Flags().StringSliceVar(&repos, "repos", nil, "subset of repo keys to include (comma-separated or repeated); default: all repos")
	cmd.Flags().BoolVar(&noHooks, "no-hooks", false, "skip every member's post-clone hooks (cheap throwaway set); worktrees and branches are otherwise identical")
	return cmd
}

func workspaceWorkforestAddRepoCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "add-repo <branch> <repo>",
		Short: "Add a single repo to an existing coordinated workforest set",
		Args:  cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			return w.WorkforestAddRepo(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), workspace.WorkforestAddRepoOptions{
				Branch: args[0],
				Repo:   args[1],
			})
		},
	}
}

func workspaceWorkforestRemoveRepoCmd() *cobra.Command {
	var force bool
	cmd := &cobra.Command{
		Use:     "remove-repo <branch> <repo>",
		Aliases: []string{"rm-repo"},
		Short:   "Remove a single repo from an existing coordinated workforest set (does NOT delete the branch)",
		Args:    cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			return w.WorkforestRemoveRepo(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), workspace.WorkforestRemoveRepoOptions{
				Branch: args[0],
				Repo:   args[1],
				Force:  force,
			})
		},
	}
	cmd.Flags().BoolVar(&force, "force", false, "force removal even if the worktree is dirty or locked")
	return cmd
}

func workspaceWorkforestListCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "list",
		Short: "List coordinated workforest sets",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			return w.WorkforestList(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), workspace.WorkforestListOptions{})
		},
	}
}

func workspaceWorkforestRemoveCmd() *cobra.Command {
	var force bool
	cmd := &cobra.Command{
		Use:     "remove <branch>",
		Aliases: []string{"rm"},
		Short:   "Remove a coordinated workforest set (mirrors git worktree remove; does NOT delete the branch)",
		Args:    cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			return w.WorkforestRemove(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), workspace.WorkforestRemoveOptions{
				Branch: args[0],
				Force:  force,
			})
		},
	}
	cmd.Flags().BoolVar(&force, "force", false, "force removal even if worktrees are dirty or locked")
	return cmd
}

func workspaceWorkforestPruneCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "prune",
		Short: "Run git worktree prune in each canonical repo (clear stale admin entries)",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			defer w.Close()
			return w.WorkforestPrune(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), workspace.WorkforestPruneOptions{})
		},
	}
}

func workspaceLockCmd(terminal *string) *cobra.Command {
	var allowMissingEdges bool
	cmd := &cobra.Command{
		Use:   "lock",
		Short: "Derive and write pn-workspace.lock.json",
		Long:  "Evaluate flake inputs, build edges, resolve terminal, and write pn-workspace.lock.json atomically. Exits non-zero and preserves any existing lock file if validation errors are found.",
		RunE: func(cmd *cobra.Command, args []string) error {
			w, err := openWorkspace()
			if err != nil {
				return err
			}
			ctx := cmd.Context()
			out := cmd.OutOrStdout()
			errOut := cmd.ErrOrStderr()
			return runWithHooks(ctx, w, "lock", func() error {
				if err := w.WriteDerivedLockTo(ctx, w.Root(), out, *terminal, allowMissingEdges); err != nil {
					fmt.Fprintln(errOut, err)
					return err
				}
				fmt.Fprintln(out, "pn-workspace.lock.json written")
				return nil
			})
		},
	}
	cmd.Flags().BoolVar(&allowMissingEdges, "allow-missing-edges", false,
		"write the lock even if a repo's flake inputs fail to evaluate (edges for that repo are omitted; risks a build resolving that sibling from its published locked input)")
	return cmd
}

// printDeclaredHooks echoes every [[hooks]] and [[repos.*.hooks]] run line so the
// operator reviews exactly what `pn workspace allow` will trust (bead pg2-oymai).
func printDeclaredHooks(out io.Writer, cfg *workspace.WorkspaceConfig) {
	any := false
	for _, h := range cfg.Hooks {
		for _, r := range h.Run {
			fmt.Fprintf(out, "  [workspace] when=%v run: %s\n", h.When, r)
			any = true
		}
	}
	keys := make([]string, 0, len(cfg.Repos))
	for k := range cfg.Repos {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		for _, h := range cfg.Repos[k].Hooks {
			for _, r := range h.Run {
				fmt.Fprintf(out, "  [repos.%s] when=%v run: %s\n", k, h.When, r)
				any = true
			}
		}
	}
	if !any {
		fmt.Fprintln(out, "  (no hooks declared)")
	}
}

// workspaceAllowCmd trusts the resolved workspace root (TOFU) so its hooks may
// execute. It is intentionally NOT routed through runWithHooks — `allow` is not
// a hookable command, so no hook can fire for it. (bead pg2-oymai)
func workspaceAllowCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "allow",
		Short: "Trust this workspace's pn-workspace.toml hooks (trust-on-first-use)",
		Long: "Record trust for the resolved workspace root so its [[hooks]] and\n" +
			"[[repos.*.hooks]] may execute. The declared hook commands are echoed for\n" +
			"review. Editing pn-workspace.toml re-blocks until you run this again. See ADR-0019.",
		RunE: func(cmd *cobra.Command, args []string) error {
			root, err := resolveWorkspaceRoot("")
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			if w, oerr := workspace.Open(root, exec.NewRealRunner()); oerr == nil {
				defer w.Close()
				fmt.Fprintf(out, "hooks declared in %s:\n", root)
				printDeclaredHooks(out, w.Config())
			}
			if err := trust.Allow(root); err != nil {
				return err
			}
			fmt.Fprintf(out, "trusted workspace hooks in %s\n", root)
			return nil
		},
	}
}

// workspaceDenyCmd revokes trust for the resolved workspace root. (bead pg2-oymai)
func workspaceDenyCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "deny",
		Short: "Revoke trust for this workspace's hooks",
		RunE: func(cmd *cobra.Command, args []string) error {
			root, err := resolveWorkspaceRoot("")
			if err != nil {
				return err
			}
			if err := trust.Deny(root); err != nil {
				return err
			}
			fmt.Fprintf(cmd.OutOrStdout(), "revoked hook trust for %s\n", root)
			return nil
		},
	}
}
