# shellcheck shell=bash

# pnwf: deterministic helper for the workforest work-cycle (fork/validate/
# land/cleanup). Thin layer over `pn` + `git`: reads `pn workspace info
# --json` and a workspace's own `pn-workspace.lock.json`, and shells guarded
# git primitives from pnwf-lib.bash. Never re-derives the workspace graph.

show_help() {
  cat <<'HELP'
pnwf: deterministic helper for the workforest work-cycle

Usage: pnwf <subcommand> [OPTIONS]

Subcommands (read-only, implemented):
  resolve [--set]   Print {canonical_root, in_workforest, set_dir,
                     pn_workspace_root} as JSON for the resolved workspace.
  repos [--set]     Print member repo keys, one per line, in the resolved
                     workspace's own topological order.
  stage [--set]     Print the resolved set's lifecycle stage:
                     work | ready-to-land | resuming-land | landed.
  fork-preflight <branch> [--repos a,b]
                     Pre-flight checks before forking a workforest set on
                     <branch>. Prints "proceed", "resume", or "stop" on the
                     first line, followed by a reason line. "stop" also
                     covers a canonical path git cannot read as a
                     working-tree root: that fails CLOSED and is diagnosed
                     as unreadable rather than called off-primary or dirty.
  land-plan <branch>
                     Print the topo-ordered member repos of <branch>'s set
                     that still need landing (present worktree, neither an
                     ancestor of primary nor patch-equivalent to it), one per
                     line. Absent worktrees (already landed) are skipped; a
                     landed-equivalent member, or one whose branch is absent
                     (lander deleted it, worktree kept), is skipped and named
                     on stderr.
  cleanup <branch> [--force-dirty-worktree-removal] [--force-unlanded-branch-removal]
                     Best-effort teardown of <branch>'s set from the
                     canonical clone: removes worktree + branch (via
                     `wtdone`, guarded against a blocking process still
                     anchored inside the worktree) for every landed member
                     (ancestor of primary, or patch-equivalent to it with no
                     merge commit; the latter branch is deleted by
                     compare-and-swap on its tip), keeps (and reports) the
                     rest. Removes the set directory itself only when nothing
                     was kept. A `pn-update/<stamp>` branch (no set dir or
                     lock) instead tears down each worktree under
                     <workforests_dir>/.pn-update/<repo>-<stamp>.
  status <branch>   Print a per-repo table for <branch>'s set: member,
                     label (landed/landed-equivalent/not-started/blocked/
                     kept), reason.
  residue [--set]   Print JSON: an array of {repo, paths, mid_rebase} for
                     each member of the resolved workspace's own lock that
                     is dirty (uncommitted changes, tracked or untracked) or
                     mid-rebase. A clean, non-mid-rebase member is OMITTED --
                     "[]" means every present member is clean and not
                     mid-rebase.

Subcommands (mutating WORK-recipe helpers, not read-only probes):
  publish-canonical [--set]
                     The publish half of sync-fetch on its own: pushes each
                     member's CANONICAL clone primary to origin if locally
                     ahead (same divergence pre-flight and exit codes). Lets a
                     caller that survives long commands (the main session, in
                     the background) absorb a slow pre-push hook; follow with
                     `sync-fetch --no-publish`.
  sync-fetch [--set] [--no-publish]
                     Per present member (topo order): first publishes the
                     member's CANONICAL clone's primary branch to origin if
                     it is locally ahead (never --force; no-op for the
                     common not-ahead case, and for a canonical with no
                     remote) -- bd pg2-xl9ez, prevents that canonical's
                     unpushed commits from being replayed with new shas by
                     the rebase below. Then `git fetch origin`, then rebase
                     onto the remote primary. Pre-flight refuses a member
                     whose working tree is dirty -- with `rebase.autoStash`
                     on, git would NOT refuse but could leave a conflicted
                     autostash behind while reporting success. Stops on the
                     FIRST failure, reporting the member + worktree/
                     canonical path; recovery is agent-owned. --no-publish skips the
                     canonical push and refuses (exit 14) a member whose
                     canonical is still ahead (run publish-canonical first).
  update-relock [--set] [--scope siblings|flake|full]
                     Relock every present member IN PLACE, by shelling
                     `pn workspace update --in-place --scope <scope>` for the
                     whole set (default scope flake: every flake input of
                     every repo; per-package locks untouched; full also runs
                     each update-locks.sh). Prints `update-relock: trace <id>`
                     when pn reported a trace id.
                     Pre-flight refuses any member with an upstream (an
                     in-place relock would push it), a dirty tree, or a git
                     state it cannot read -- the no-remote-write guard fails
                     CLOSED, and an unreadable member is diagnosed as such
                     rather than called dirty. On success it also refuses to
                     report done if the relock skipped any member (incomplete
                     relock).

Options:
  -h, --help        Show this help message
  -v, --version     Show version information

--set (on resolve/repos/stage/sync-fetch/publish-canonical/update-relock): guard — exit
13 unless the resolved workspace is inside a coordinated workforest set
(in_workforest=true).

Exit codes:
  0    success
  1    generic / unplanned failure (a failed `pn workspace info` probe, a
       missing lock file, an unresolvable primary branch, ...). Carries no
       branchable meaning: read stderr, do not branch on it.
  2    usage error: unknown option, argument or subcommand; a missing or
       extra <branch>; a bare `pnwf` with no subcommand
  3-9  sync-fetch only: 3 rebase stopped mid-way, 4 rebase refused, 5 rebase
       state indeterminate, 6 member worktree dirty, 7 dirtiness unknown, 8
       canonical clone anomaly, 9 canonical ahead-status unknown
  10   sync-fetch only: canonical push failed
  11   sync-fetch only: a canonical is ahead AND behind origin (halts the run)
  12   sync-fetch only: `git fetch origin` failed
  14   sync-fetch --no-publish only: a canonical is still ahead (unpublished)
  13   --set guard: not inside a coordinated workforest set
  (the per-code recovery for 3-12 is listed in the sync-fetch recovery
  table in pnwf.sh's header comment and in pn-workspace-rules/agents/
  pnwf-runner.md)

fork-preflight/land-plan/cleanup/status take <branch> explicitly and derive
the set directory from canonical_root + workforests_dir — they work whether
invoked from the canonical root or from inside any set.

Examples:
  pnwf resolve
  pnwf repos --set
  pnwf stage --set
  pnwf fork-preflight my-branch
  pnwf fork-preflight my-branch --repos repoA,repoB
  pnwf land-plan my-branch
  pnwf cleanup my-branch
  pnwf status my-branch
  pnwf publish-canonical --set
  pnwf sync-fetch --set
  pnwf sync-fetch --set --no-publish
  pnwf update-relock --set
  pnwf update-relock --set --scope full
  pnwf residue --set
HELP
}

# Exit-code contract (code-file-standards "Exit Codes"; base F-23, bead
# pg2-w4vs4s): 1 is the GENERIC / UNPLANNED failure and carries no branchable
# meaning; 2 is a usage error (die_usage); every specific, branchable
# condition has its own distinct code >= 3 (table in show_help).
PNWF_EXIT_SET_GUARD=13

die() {
  echo "pnwf: error: $1" >&2
  exit "${2:-1}"
}

# Usage error (unknown argument/option/subcommand, missing or extra operand,
# bare invocation): always exit 2, never 1.
die_usage() {
  echo "pnwf: error: $1" >&2
  exit 2
}

# Runs `pn workspace info --json` with any inherited PN_WORKSPACE_ROOT
# cleared first (H2 / CRUX guard). `pn` honors an exported PN_WORKSPACE_ROOT
# BEFORE its cwd upward-walk, so a stale value left over from a prior shell
# (e.g. still pointing at the canonical root) would make this read the
# CANONICAL workspace even while cwd is inside a set — silently defeating
# every location guard below. Every subcommand MUST route through this
# helper rather than calling `pn workspace info --json` directly.
_pnwf_info_json() {
  env -u PN_WORKSPACE_ROOT pn workspace info --json
}

# Shared location guard for resolve/repos/stage: when require_set=1, dies
# unless in_workforest is exactly "true". Centralizing this keeps the guard
# behavior (and its message) identical across all three subcommands.
_pnwf_require_set_guard() {
  local subcommand="$1" require_set="$2" in_workforest="$3" root="$4"
  if [[ $require_set -eq 1 && $in_workforest != "true" ]]; then
    die "$subcommand --set: expected to be inside a workforest set, but the resolved root ($root) is not in_workforest" "$PNWF_EXIT_SET_GUARD"
  fi
}

# Resolves <canonical_root> and the on-disk set directory for <branch> from
# the CURRENT `_pnwf_info_json`. canonical_root + workforests_dir are stable
# regardless of whether cwd is the canonical root or inside any set (the Go
# side derives canonical_root by walking back up out of a set — see
# modules/pn/internal/workspace/info.go's canonicalRoot()) — so
# fork-preflight/land-plan/cleanup/status work the same either way, and can
# name a DIFFERENT branch's set than the one cwd happens to be inside.
# Prints "canonical_root<TAB>set_dir".
_pnwf_resolve_set_dir() {
  local branch="$1" info canonical_root workforests_dir
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  canonical_root=$(printf '%s' "$info" | jq -r '.canonical_root')
  workforests_dir=$(printf '%s' "$info" | jq -r '.workforests_dir')
  printf '%s\t%s\n' "$canonical_root" "$canonical_root/$workforests_dir/$branch"
}

cmd_resolve() {
  local require_set=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf resolve [--set]

Print JSON: canonical_root, in_workforest, set_dir, pn_workspace_root.
pn_workspace_root is the explicit PN_WORKSPACE_ROOT=<value> that other
stages should pin to for this workspace (avoids re-walking cwd, and avoids
inheriting a stale exported PN_WORKSPACE_ROOT).

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "resolve: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest canonical_root root set_dir
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  canonical_root=$(printf '%s' "$info" | jq -r '.canonical_root')
  root=$(printf '%s' "$info" | jq -r '.root')

  _pnwf_require_set_guard resolve "$require_set" "$in_workforest" "$root"

  if [[ $in_workforest == "true" ]]; then
    set_dir="$root"
  else
    set_dir=""
  fi

  jq -n \
    --arg canonical_root "$canonical_root" \
    --argjson in_workforest "$in_workforest" \
    --arg set_dir "$set_dir" \
    --arg pn_workspace_root "$root" \
    '{
      canonical_root: $canonical_root,
      in_workforest: $in_workforest,
      set_dir: (if $set_dir == "" then null else $set_dir end),
      pn_workspace_root: $pn_workspace_root
    }'
}

cmd_repos() {
  local require_set=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf repos [--set]

Print member repo keys, one per line, in the resolved workspace's own
topological order (read from its own pn-workspace.lock.json — a subset
set's own lock lists only its members).

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "repos: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest root lock_file
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  root=$(printf '%s' "$info" | jq -r '.root')

  _pnwf_require_set_guard repos "$require_set" "$in_workforest" "$root"

  lock_file="$root/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  pnwf_topo_order "$lock_file"
}

cmd_stage() {
  local require_set=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf stage [--set]

Print the resolved set's lifecycle stage, derived from git:
  work           uncommitted changes in a present member worktree
  ready-to-land  clean, and every member worktree present, and >=1 member
                 branch is ahead of primary
  resuming-land  some member worktrees are absent AND >=1 member branch
                 (present or absent) is not landed
  landed         every member branch is an ancestor of primary, patch-
                 equivalent to it (rebased and landed), or gone

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "stage: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest root canonical_root lock_file
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  root=$(printf '%s' "$info" | jq -r '.root')
  canonical_root=$(printf '%s' "$info" | jq -r '.canonical_root')

  _pnwf_require_set_guard stage "$require_set" "$in_workforest" "$root"

  lock_file="$root/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  # The set lives at <workforests_dir>/<branch> (pn's WorkforestAdd), so the
  # branch name is the resolved root's own last path segment. Pure parameter
  # expansion (no `basename` process) — root is always an absolute path with
  # no trailing slash per `pn workspace info --json`.
  local branch="${root##*/}"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")
  [[ ${#members[@]} -gt 0 ]] || die "no members found in $lock_file"

  local any_dirty=0 any_worktree_absent=0 any_unlanded=0 any_ahead=0
  local member member_setpath member_canonical primary ahead status

  for member in "${members[@]}"; do
    member_setpath="$root/$member"
    member_canonical="$canonical_root/$member"

    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"

    if pnwf_worktree_present "$root" "$member"; then
      if pnwf_working_tree_dirty "$member_setpath"; then
        any_dirty=1
      fi
      ahead=$(pnwf_ahead_of_primary "$member_setpath" "$branch" "$primary") ||
        die "could not compute ahead-of-primary for member '$member'"
      if [[ $ahead -gt 0 ]]; then
        any_ahead=1
      fi
    else
      any_worktree_absent=1
    fi

    status=$(pnwf_landed_state "$member_canonical" "$branch" "$primary") ||
      die "could not resolve landed status for member '$member'"
    if [[ $status == "not-landed" ]]; then
      any_unlanded=1
    fi
  done

  if [[ $any_dirty -eq 1 ]]; then
    echo "work"
  elif [[ $any_worktree_absent -eq 1 && $any_unlanded -eq 1 ]]; then
    echo "resuming-land"
  elif [[ $any_unlanded -eq 0 ]]; then
    echo "landed"
  elif [[ $any_ahead -eq 1 ]]; then
    echo "ready-to-land"
  else
    die "could not determine lifecycle stage for branch '$branch'"
  fi
}

cmd_fork_preflight() {
  local branch="" repos_csv=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --repos)
      [[ $# -ge 2 ]] || die_usage "fork-preflight: --repos requires a value"
      repos_csv="$2"
      shift
      ;;
    --repos=*)
      repos_csv="${1#--repos=}"
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf fork-preflight <branch> [--repos a,b]

Pre-flight checks before forking a coordinated workforest set on <branch>.
Prints one of "proceed", "resume", or "stop" on the first line, followed by
a reason line. Checks, in order (first match wins):
  1. not nested       — cwd must NOT already be inside a workforest set.
  2. canonical readable — git must read every checked repo's path as the
                          ROOT of a working tree, and must actually ACT on
                          that path. One it cannot reports "stop", naming
                          only what the probe found: `git -C` WALKS UP, so
                          an unconfirmed path would answer checks 3 and 4
                          with an ENCLOSING repository's state, exit 0 and
                          no diagnostic. A working tree REDIRECTED elsewhere
                          (commonly a stale 'core.worktree') is the same
                          failure and is caught here too, because check 3
                          would otherwise report a truthful "healthy" about
                          the wrong tree.
  3. canonical clean   — every checked repo must be on its primary branch
                          and clean (R-3/R-8; a stop-and-report, never a
                          warn-and-continue).
  4. resume detection   — the set dir and/or <branch> already existing in
                          any checked repo reports "resume" (the caller
                          decides resume-vs-discard, not this tool). If
                          whether <branch> exists cannot be read in a
                          repo check 2 confirmed, that reports "stop".
Otherwise: "proceed".

--repos a,b: restrict checks 2/3/4 to this comma-separated subset of the
canonical workspace's repos (default: all of them).
HELP
      exit 0
      ;;
    --*)
      die_usage "fork-preflight: unknown argument: $1"
      ;;
    *)
      [[ -z $branch ]] || die_usage "fork-preflight: unexpected extra argument: $1"
      branch="$1"
      ;;
    esac
    shift
  done
  [[ -n $branch ]] || die_usage "fork-preflight: <branch> is required"

  local info in_workforest canonical_root workforests_dir
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  canonical_root=$(printf '%s' "$info" | jq -r '.canonical_root')
  workforests_dir=$(printf '%s' "$info" | jq -r '.workforests_dir')

  # (1) not nested.
  if [[ $in_workforest == "true" ]]; then
    echo "stop"
    echo "reason: cwd is already inside a workforest set (in_workforest=true); fork-preflight must run from the canonical workspace root"
    return 0
  fi

  # Repos to check: --repos filter, else every repo in the canonical info.
  local repo_tsv
  # `. as $r` binds the current repos[] object to a variable BEFORE the
  # `$want | index(...)` pipe below; that pipe rebinds `.` to $want itself
  # for evaluating its argument, so a bare `.name` there would try to index
  # the $want ARRAY (a jq type error) rather than the repo object -- $r.name
  # is a variable reference and stays correct regardless of the ambient `.`.
  repo_tsv=$(printf '%s' "$info" | jq -r --arg repos_csv "$repos_csv" '
    (if $repos_csv == "" then null else ($repos_csv | split(",")) end) as $want
    | .repos[] | . as $r
    | select($want == null or ($want | index($r.name)) != null)
    | [$r.name, $r.path] | @tsv
  ')

  # (2) canonical READABLE, then (3) on primary + clean, for every checked repo.
  #
  # THE ROOT CONFIRMATION COMES FIRST, AND IT IS WHY THIS LOOP HAS A SECOND
  # BUCKET. Every question this subcommand asks is put to git as
  # `git -C <path> …`, and that does NOT fail for a path which merely sits
  # INSIDE a repository: rev-parse WALKS UP, so `symbolic-ref HEAD`,
  # `status --porcelain` and `rev-parse refs/heads/<branch>` all answer for the
  # ENCLOSING repository, with exit 0 and no diagnostic. Verified 2026-08-14
  # (bd pg2-xc9b7): with the workspace root itself a clean git repo and a member
  # path that is a plain directory inside it, this subcommand printed `proceed`
  # for a canonical checkout it had never read, and `resume` naming that member
  # for a branch that existed only in the enclosing repo. `proceed` is the fork
  # stage's go/no-go and `fork-workforest`'s contract on a canonical anomaly is
  # to HALT (R-3/R-8), never to work around one -- so an unreadable path MUST
  # fail CLOSED, and of the three outcomes `stop` is the one that means HALT.
  # `resume` would be wrong for it (it invites a resume-vs-discard decision on a
  # path nothing has read) and `proceed` is the fail-open itself.
  #
  # It is bucketed SEPARATELY from bad_repos because "off primary / dirty" is a
  # finding about a repo that WAS read. Reporting it for a path never read is
  # the conflation this change removes, and the pre-existing message would have
  # done exactly that -- `pnwf_canonical_on_primary_and_clean` returns its
  # probe's own rc (128) for an unreadable path, which `if !` cannot tell from
  # its rc 1 "genuinely off-primary or dirty" (bd pg2-deonn is the same shape,
  # one guard over).
  #
  # A REDIRECTED WORKING TREE IS THE SAME FAILURE AND IS CAUGHT BY THE SAME
  # CONFIRMATION, so it does NOT get a third bucket. A stale `core.worktree`
  # (observed 2026-08-14 in the homelab canonical clone, left by an interrupted
  # `pn workspace update`) points git at another directory, and there the (3)
  # pass is not merely unreadable but WRONG: `symbolic-ref` and `status` both
  # succeed, reporting a truthful "healthy" about a tree that is not this member.
  # `pnwf_worktree_root_state`'s `--is-inside-work-tree` probe answers `false`
  # for it, so the ordering here is what makes (3) trustworthy at all -- the
  # earlier `pnwf_worktree_root_ok` established the same fact by comparing
  # `--show-toplevel` against the member path and is folded into the state probe
  # (see its header). What MUST survive is the ordering and the fact that the
  # relayed detail names the redirect as a possible cause: attributing it to (3)
  # sends the operator to inspect a working tree whose state is not the problem.
  local bad_repos="" unreadable_repos="" name path primary
  local root_line root_state root_detail on_primary_rc
  while IFS=$'\t' read -r name path; do
    [[ -n $name ]] || continue

    root_line=$(pnwf_worktree_root_state "$path")
    root_state=${root_line%%$'\t'*}
    root_detail=${root_line#*$'\t'}
    case "$root_state" in
    confirmed) : ;;
    indeterminate)
      unreadable_repos+="${unreadable_repos:+; }$name -- $root_detail"
      continue
      ;;
    *)
      # Documented as two states, so anything else means the probe itself
      # changed under this caller. Route it to the same refusal rather than
      # inventing an answer for it, and name no cause.
      unreadable_repos+="${unreadable_repos:+; }$name -- the working-tree-root probe returned the UNRECOGNISED state '$root_state' for '$path'"
      continue
      ;;
    esac

    primary=$(pnwf_resolve_primary_branch "$path") ||
      die "could not resolve primary branch for repo '$name'"

    # Guarded and ENUMERATED, not `if ! …`. `pnwf_canonical_on_primary_and_clean`
    # is a tri-state -- 0 on-primary-and-clean, 1 established off-primary or
    # dirty, its probe's own rc (typically 128) when neither could be read -- and
    # `if !` collapsed 1 with 128, then attributed BOTH to "expected on
    # '<primary>', clean". A repo whose ref store git cannot parse (an
    # unparseable `packed-refs` reaches here: the path IS a working-tree root, so
    # the confirmation above passes, while `symbolic-ref` and `status` both exit
    # 128) was therefore reported as off-primary or dirty, neither of which had
    # been established. Same shape as the guard above, one probe over.
    on_primary_rc=0
    pnwf_canonical_on_primary_and_clean "$path" "$primary" || on_primary_rc=$?
    case "$on_primary_rc" in
    0) : ;;
    1) bad_repos+="${bad_repos:+, }$name (expected on '$primary', clean)" ;;
    *)
      unreadable_repos+="${unreadable_repos:+; }$name -- git could not establish whether '$path' is on '$primary' with a clean tree (probe rc=$on_primary_rc); the probe's own diagnostic is on stderr"
      ;;
    esac
  done <<<"$repo_tsv"

  if [[ -n $unreadable_repos ]]; then
    echo "stop"
    echo "reason: git could not read the canonical state for: $unreadable_repos. Every fork-preflight check asks git about the repo at that path, so this reports only what the probe itself found. Inspect the named path(s), then re-run 'pnwf fork-preflight'.${bad_repos:+ Separately, for repos that WERE read, canonical is not clean/on-primary for: $bad_repos}"
    return 0
  fi

  if [[ -n $bad_repos ]]; then
    echo "stop"
    echo "reason: canonical is not clean/on-primary for: $bad_repos"
    return 0
  fi

  # (4) resume detection: the set dir itself, or the branch already existing
  # in any checked repo (`pn workspace workforest add` errors on an existing
  # set dir and reuses an existing branch's stale tip — see workforest.go's
  # pre-flight; pnwf reports it and leaves resume-vs-discard to the caller).
  local resume_reasons=""
  if pnwf_worktree_present "$canonical_root/$workforests_dir" "$branch"; then
    resume_reasons+="set directory already exists at $canonical_root/$workforests_dir/$branch"
  fi

  # `pnwf_branch_state` is a TRI-state and every state is enumerated: "absent"
  # is the only one that may be passed over silently. Reached only for a repo
  # check (2) above already CONFIRMED as a working-tree root, so `indeterminate`
  # here is a ref store git cannot read INSIDE a real repo -- narrower than
  # check (2)'s, and still asserting no cause about the repo.
  #
  # It is a FAIL-CLOSED BACKSTOP, not a path with its own fixture, and that is
  # stated rather than left for a reader to assume: on git 2.54 the only
  # corruption that makes `rev-parse --verify refs/heads/<branch>` exit 128
  # instead of 1 is an unparseable `packed-refs`, and git loads that same file
  # for `symbolic-ref` and `status`, so check (2) stops first every time. What
  # this branch buys is that the outcome does not depend on check (2) still being
  # there: were the root confirmation above removed, this would still refuse
  # rather than read a false "absent" as a reason to proceed. The library probe
  # is where that state is pinned by a test, since it can be called on its own.
  local existing_branch_repos="" unreadable_branch_repos=""
  local branch_line branch_state branch_detail
  while IFS=$'\t' read -r name path; do
    [[ -n $name ]] || continue
    branch_line=$(pnwf_branch_state "$path" "$branch")
    branch_state=${branch_line%%$'\t'*}
    branch_detail=${branch_line#*$'\t'}
    case "$branch_state" in
    absent) : ;;
    exists)
      existing_branch_repos+="${existing_branch_repos:+, }$name"
      ;;
    indeterminate)
      unreadable_branch_repos+="${unreadable_branch_repos:+; }$name -- $branch_detail"
      ;;
    *)
      unreadable_branch_repos+="${unreadable_branch_repos:+; }$name -- the branch probe returned the UNRECOGNISED state '$branch_state' for '$path'"
      ;;
    esac
  done <<<"$repo_tsv"
  if [[ -n $existing_branch_repos ]]; then
    resume_reasons+="${resume_reasons:+; }branch '$branch' already exists in: $existing_branch_repos"
  fi

  # A `stop` OUTRANKS a `resume`, and that ordering is the fail-closed half:
  # `resume` hands the caller a resume-vs-discard decision (fork-workforest
  # step 3), which cannot be made while it is unknown whether <branch> exists in
  # one of the repos the set would span. Whatever resume evidence WAS found is
  # carried into the same reason so the operator sees the whole picture.
  if [[ -n $unreadable_branch_repos ]]; then
    echo "stop"
    echo "reason: whether branch '$branch' already exists could NOT be determined for: $unreadable_branch_repos. Inspect the named repo(s), then re-run 'pnwf fork-preflight'.${resume_reasons:+ Separately, for repos that WERE read: $resume_reasons}"
    return 0
  fi

  if [[ -n $resume_reasons ]]; then
    echo "resume"
    echo "reason: $resume_reasons"
    return 0
  fi

  echo "proceed"
  echo "reason: canonical is clean and on primary for all checked repos, and no existing set or branch was found for '$branch'"
}

cmd_land_plan() {
  local branch=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
      cat <<'HELP'
Usage: pnwf land-plan <branch>

Print the topo-ordered member repos of <branch>'s set that still need
landing, one per line, from the SET's OWN pn-workspace.lock.json (subset
sets only enumerate their own members). A member is included when its
worktree is present AND it is neither an ancestor of its primary branch nor
patch-equivalent to it (git cherry prints no + line and the branch has no
merge commit: rebased and already landed). An absent worktree is skipped
(FF-4 already removed it — already landed). A landed-equivalent member is
skipped from stdout and named on stderr. A member whose worktree is present
but whose branch is ABSENT is also treated as landed (the lander deleted the
branch and kept the worktree, e.g. --keep-source-worktree, parking it on a
placeholder branch): it is skipped from stdout and named on stderr, matching
`pnwf cleanup`.
Never aborts on an absent member branch (guarded).
HELP
      exit 0
      ;;
    --*)
      die_usage "land-plan: unknown argument: $1"
      ;;
    *)
      [[ -z $branch ]] || die_usage "land-plan: unexpected extra argument: $1"
      branch="$1"
      ;;
    esac
    shift
  done
  [[ -n $branch ]] || die_usage "land-plan: <branch> is required"

  local resolved canonical_root setdir lock_file
  resolved=$(_pnwf_resolve_set_dir "$branch")
  canonical_root="${resolved%%$'\t'*}"
  setdir="${resolved#*$'\t'}"
  lock_file="$setdir/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")

  local member member_canonical primary status
  for member in "${members[@]}"; do
    pnwf_worktree_present "$setdir" "$member" || continue

    member_canonical="$canonical_root/$member"
    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"
    status=$(pnwf_landed_state "$member_canonical" "$branch" "$primary") ||
      die "could not resolve landed status for member '$member'"
    case "$status" in
    landed) ;;
    landed-equivalent)
      echo "$member: landed-equivalent (patch-equivalent to $primary; nothing to land)" >&2
      ;;
    absent)
      # Same verdict as `pnwf cleanup`: the lander deleted the branch (e.g.
      # `pg-git-lander land --keep-source-worktree`) and left the worktree.
      echo "$member: landed (branch '$branch' absent from $member_canonical; worktree awaiting teardown)" >&2
      ;;
    *)
      echo "$member"
      ;;
    esac
  done
}

cmd_status() {
  local branch=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
      cat <<'HELP'
Usage: pnwf status <branch>

Print a per-repo table for <branch>'s set (member, label, reason), one line
per member, tab-separated. label is one of:
  landed        worktree already removed (FF-4 completed), or nothing to do.
  landed-equivalent  worktree present, clean, branch not an ancestor of
                primary but patch-equivalent to it (rebased and landed).
  not-started   worktree present, clean, no commits ahead of primary yet.
  blocked       worktree present, but dirty, or its branch ref is missing
                (unless parked on a merged pg-git-lander/idle/* placeholder,
                which reads landed: pending teardown).
  kept          worktree present, clean, ahead of primary, not yet landed.
Members come from the set's own pn-workspace.lock.json (subset-aware).
Used by the land and cleanup skills for their operator reports.
HELP
      exit 0
      ;;
    --*)
      die_usage "status: unknown argument: $1"
      ;;
    *)
      [[ -z $branch ]] || die_usage "status: unexpected extra argument: $1"
      branch="$1"
      ;;
    esac
    shift
  done
  [[ -n $branch ]] || die_usage "status: <branch> is required"

  local resolved canonical_root setdir lock_file
  resolved=$(_pnwf_resolve_set_dir "$branch")
  canonical_root="${resolved%%$'\t'*}"
  setdir="${resolved#*$'\t'}"
  lock_file="$setdir/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")

  local member member_canonical primary classified label reason
  for member in "${members[@]}"; do
    member_canonical="$canonical_root/$member"
    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"
    classified=$(pnwf_classify_member "$setdir" "$member" "$member_canonical" "$branch" "$primary") ||
      die "could not classify member '$member'"
    label="${classified%%$'\t'*}"
    reason="${classified#*$'\t'}"
    printf '%s\t%s\t%s\n' "$member" "$label" "$reason"
  done
}

cmd_residue() {
  local require_set=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf residue [--set]

Print JSON: an array of {repo, paths, mid_rebase} for each member of the
resolved workspace's own lock that is dirty (uncommitted changes, tracked or
untracked) or mid-rebase. A clean, non-mid-rebase member is OMITTED --
"[]" means every present member is clean and not mid-rebase. An absent
worktree (already landed/removed elsewhere) is skipped, consistent with
every other member-iterating subcommand.

paths are repo-relative, read via `git status --porcelain
--untracked-files=normal` -- the include-untracked REPORTING definition of
dirty (see pnwf_working_tree_dirty's header in pnwf-lib.bash for how this
differs from update-relock's narrower tracked-only GATE definition: a member
whose only residue is untracked files is reported here even though that
pre-flight would relock it without complaint).

mid_rebase is read via `git rev-parse --git-path rebase-merge`/`rebase-apply`
run against the member itself (pnwf_rebase_in_progress), correct whether
that prints an absolute path (the normal case inside a worktree) or one
relative to the repo (a plain clone) -- no separate `cd` into the member is
needed for that.

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "residue: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest root lock_file
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  root=$(printf '%s' "$info" | jq -r '.root')

  _pnwf_require_set_guard residue "$require_set" "$in_workforest" "$root"

  lock_file="$root/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")
  [[ ${#members[@]} -gt 0 ]] || die "no members found in $lock_file"

  local member member_setpath entry entries=()
  for member in "${members[@]}"; do
    pnwf_worktree_present "$root" "$member" || continue
    member_setpath="$root/$member"
    entry=$(pnwf_member_residue "$member_setpath" "$member") ||
      die "could not compute residue for member '$member'"
    entries+=("$entry")
  done

  if [[ ${#entries[@]} -eq 0 ]]; then
    echo '[]'
    return 0
  fi

  printf '%s\n' "${entries[@]}" | jq -s '[.[] | select(.affected) | del(.affected)]'
}

# Compare-and-swap delete of a patch-equivalent member's branch. Prints ONE
# line "<removed 0|1>\t<reason>" and returns 0. Args: canonical_dir branch
# expected_tip primary worktree_note
_pnwf_cas_delete_branch() {
  local canonical_dir="$1" branch="$2" expected_tip="$3" primary="$4" note="$5"
  local rc=0 out
  out=$(git -C "$canonical_dir" update-ref -d "refs/heads/$branch" "$expected_tip" 2>&1) || rc=$?
  if [[ $rc -ne 0 ]]; then
    printf '%s\t%s\n' "0" "$note, but the branch was kept: its tip moved before the compare-and-swap delete (git update-ref -d rc=$rc: $out)"
    return 0
  fi
  printf '%s\t%s\n' "1" "branch is patch-equivalent to $primary (not an ancestor); $note, branch deleted by compare-and-swap on tip $expected_tip"
}

# Removes a member whose feature branch is gone but whose worktree remains
# parked on a merged pg-git-lander/idle/* placeholder (left by
# `pg-git-lander land --keep-source-worktree`): removes the worktree, then
# deletes the placeholder with plain `git branch -d` (only when merged).
# Guarded like _pnwf_cleanup_remove_member; prints "<removed 0|1>\t<reason>"
# and always returns 0. A worktree on any other branch is kept untouched.
#
# Args: setdir member canonical_dir primary force_dirty
_pnwf_cleanup_remove_parked() {
  local setdir="$1" member="$2" canonical_dir="$3" primary="$4" force_dirty="$5"
  local member_setpath="$setdir/$member" placeholder
  if ! placeholder=$(pnwf_parked_placeholder "$member_setpath" "$canonical_dir" "$primary"); then
    printf '%s\t%s\n' "0" "branch absent but worktree is not parked on a merged pg-git-lander/idle/* placeholder; left in place"
    return 0
  fi

  local dirty_rc=0
  pnwf_working_tree_dirty "$member_setpath" || dirty_rc=$?
  case "$dirty_rc" in
  0)
    if [[ $force_dirty -ne 1 ]]; then
      printf '%s\t%s\n' "0" "worktree has uncommitted changes; rerun with --force-dirty-worktree-removal to remove anyway"
      return 0
    fi
    ;;
  1) : ;;
  *)
    printf '%s\t%s\n' "0" "could not check worktree cleanliness (rc=$dirty_rc)"
    return 0
    ;;
  esac

  local wt_flags=() wt_rc=0 wt_out
  [[ $dirty_rc -eq 0 ]] && wt_flags=(--force)
  git -C "$member_setpath" fsmonitor--daemon stop >/dev/null 2>&1 || true
  wt_out=$(git -C "$canonical_dir" worktree remove "${wt_flags[@]}" "$member_setpath" 2>&1) || wt_rc=$?
  if [[ $wt_rc -ne 0 ]]; then
    printf '%s\t%s\n' "0" "git worktree remove failed (rc=$wt_rc): $wt_out"
    return 0
  fi

  local br_rc=0 br_out
  br_out=$(git -C "$canonical_dir" branch -d "$placeholder" 2>&1) || br_rc=$?
  if [[ $br_rc -ne 0 ]]; then
    printf '%s\t%s\n' "0" "worktree removed, but git branch -d $placeholder failed (rc=$br_rc): $br_out"
    return 0
  fi
  printf '%s\t%s\n' "1" "branch already landed; parked worktree removed and placeholder '$placeholder' deleted"
  return 0
}

# Removes one member's worktree + branch as part of `cmd_cleanup`. Guarded
# end to end: git failures are reported, never allowed to abort the caller's
# best-effort loop (every path below explicitly `return`s 0). Prints ONE
# line: "<removed 0|1>\t<reason>".
#
# Args: setdir member canonical_dir branch primary force_dirty forced_unlanded
#       [expected_tip]
#
# expected_tip (optional) marks a patch-equivalent member (landed by patch, not
# by ancestry): the branch tip sha recorded when it was judged landed. Its
# branch is deleted by compare-and-swap (`git update-ref -d` with that sha as
# the expected old value, which fails if the tip moved), never by a bare
# `branch -d`/`-D`, and the tip is re-verified before the worktree is removed
# too, because the worktree goes first and the branch delete comes after.
_pnwf_cleanup_remove_member() {
  local setdir="$1" member="$2" canonical_dir="$3" branch="$4" primary="$5" \
    force_dirty="$6" forced_unlanded="$7" expected_tip="${8:-}"
  local member_setpath="$setdir/$member"

  if [[ -n $expected_tip ]]; then
    local cur_tip=""
    cur_tip=$(git -C "$canonical_dir" rev-parse --verify -q "refs/heads/$branch" 2>/dev/null) || cur_tip=""
    if [[ $cur_tip != "$expected_tip" ]]; then
      printf '%s\t%s\n' "0" "branch tip moved since it was judged patch-equivalent to $primary; nothing removed"
      return 0
    fi
  fi

  # The common/default path (neither force flag set): delegate the actual
  # worktree-remove + branch--d + prune MECHANICS to `wtdone` (bead
  # pg2-hpurf) rather than hand-rolling them here. `wtdone` folds in a
  # liveness guard this function never had (refuse if a process on
  # wtdone's allow-list of blocking kinds -- claude, git, shells, python,
  # editors, go, nix; WTDONE_BLOCKING_COMMANDS overrides -- is anchored inside
  # the worktree; a language server or `caffeinate` timer does not block; bead
  # pg2-qs7lp) and, via a plain (never forced) `git
  # worktree remove`, inherits git's own refusal of a dirty/untracked
  # worktree.
  #
  # The dirty pre-check below stays LOCAL, not delegated: it exists purely
  # to produce cmd_cleanup's REPORT distinction ("kept", naming the force
  # flag to rerun with) BEFORE spending a call on an outcome already known --
  # not to duplicate enforcement (wtdone/git still refuse a dirty worktree
  # on their own if this check is ever wrong). Skipping it would trade that
  # specific, actionable report line for a generic "wtdone refused: <git's
  # raw message>" -- worse for cmd_cleanup's multi-repo report, which
  # `wtdone` (a single-worktree tool with no notion of pnwf's force-flag
  # vocabulary) has no way to produce itself.
  #
  # `wtdone` is DELIBERATELY NOT a nix runtimeDep here (same rationale as
  # wsplan/default.nix's `integrate-branch-support` comment, copied
  # verbatim): it lives in phillipgreenii-nix-agent-support, which DEPENDS ON
  # this repo (phillipg-nix-repo-base), so declaring it here would invert
  # that edge into a cycle. Resolved via ambient PATH instead, exactly like
  # integrate-branch-support already is -- and, like that binary, the bats
  # check's PATH does not include it, so this suite mocks it.
  if [[ $force_dirty -ne 1 && $forced_unlanded -ne 1 ]]; then
    if pnwf_worktree_present "$setdir" "$member"; then
      local dirty_rc=0
      pnwf_working_tree_dirty "$member_setpath" || dirty_rc=$?
      case "$dirty_rc" in
      0)
        printf '%s\t%s\n' "0" "worktree has uncommitted changes; rerun with --force-dirty-worktree-removal to remove anyway"
        return 0
        ;;
      1) : ;;
      *)
        printf '%s\t%s\n' "0" "could not check worktree cleanliness (rc=$dirty_rc)"
        return 0
        ;;
      esac
    fi

    local wt_out wt_rc=0
    wt_out=$(wtdone "$branch" --cc "$canonical_dir" 2>&1) || wt_rc=$?
    if [[ $wt_rc -ne 0 ]]; then
      # wtdone removes the worktree first and then runs a plain `git branch
      # -d`, which refuses a patch-equivalent (rebased) branch. For such a
      # member the removed worktree is the expected half-success; any other
      # refusal (a blocking process, a dirty tree) leaves the worktree in
      # place and is reported as before.
      if [[ -z $expected_tip ]] || pnwf_worktree_present "$setdir" "$member"; then
        printf '%s\t%s\n' "0" "wtdone refused (rc=$wt_rc): $wt_out"
        return 0
      fi
    fi
    if [[ -n $expected_tip ]]; then
      _pnwf_cas_delete_branch "$canonical_dir" "$branch" "$expected_tip" "$primary" "worktree removed (via wtdone)"
      return 0
    fi
    printf '%s\t%s\n' "1" "branch was an ancestor of $primary; worktree + branch removed (via wtdone)"
    return 0
  fi

  # Force paths only, from here down: --force-dirty-worktree-removal and/or
  # --force-unlanded-branch-removal deliberately bypass safety checks
  # `wtdone` will never perform on their behalf (removing a DIRTY worktree,
  # or `-D`-deleting an UNMERGED branch) -- kept hand-rolled. These paths run
  # NO process-liveness check at all (wtdone's guard is not in play): the
  # operator opting into a force flag owns that risk (bead pg2-puafi ruling).
  if pnwf_worktree_present "$setdir" "$member"; then
    local dirty_rc=0
    pnwf_working_tree_dirty "$member_setpath" || dirty_rc=$?
    case "$dirty_rc" in
    0)
      if [[ $force_dirty -ne 1 ]]; then
        printf '%s\t%s\n' "0" "worktree has uncommitted changes; rerun with --force-dirty-worktree-removal to remove anyway"
        return 0
      fi
      ;;
    1) : ;;
    *)
      printf '%s\t%s\n' "0" "could not check worktree cleanliness (rc=$dirty_rc)"
      return 0
      ;;
    esac

    local wt_flags=() wt_rc=0 wt_out
    [[ $dirty_rc -eq 0 ]] && wt_flags=(--force)
    # Stop this worktree's fsmonitor daemon before removing the worktree
    # (best-effort). The daemon is keyed by worktree path and is NOT torn down
    # by `git worktree remove`, so skipping this orphans it (it lingers until
    # killed). It may be absent (fsmonitor off / never started), so ignore any
    # failure. Same idea as the pn Go teardown sites (bead pg2-fnjfs).
    git -C "$member_setpath" fsmonitor--daemon stop >/dev/null 2>&1 || true
    wt_out=$(git -C "$canonical_dir" worktree remove "${wt_flags[@]}" "$member_setpath" 2>&1) || wt_rc=$?
    if [[ $wt_rc -ne 0 ]]; then
      printf '%s\t%s\n' "0" "git worktree remove failed (rc=$wt_rc): $wt_out"
      return 0
    fi
  fi

  if [[ -n $expected_tip ]]; then
    _pnwf_cas_delete_branch "$canonical_dir" "$branch" "$expected_tip" "$primary" "worktree removed"
    return 0
  fi

  # Landed members use plain -d (git itself confirms it's merged); a forced
  # not-landed removal uses -D (the whole point of the --force-… flag is to
  # discard commits git would otherwise refuse to drop).
  local branch_flag="-d" br_rc=0 br_out
  [[ $forced_unlanded -eq 1 ]] && branch_flag="-D"
  br_out=$(git -C "$canonical_dir" branch "$branch_flag" "$branch" 2>&1) || br_rc=$?
  if [[ $br_rc -ne 0 ]]; then
    printf '%s\t%s\n' "0" "git branch $branch_flag failed (rc=$br_rc): $br_out"
    return 0
  fi

  if [[ $forced_unlanded -eq 1 ]]; then
    printf '%s\t%s\n' "1" "not landed, but forcibly removed via --force-unlanded-branch-removal"
  else
    printf '%s\t%s\n' "1" "branch was an ancestor of $primary; worktree + branch removed"
  fi
}

# Tears down the per-repo worktrees a `pn workspace update` run leaves under
# <workforests_dir>/.pn-update/<repo>-<stamp> (branch pn-update/<stamp>).
# There is no set dir or set lock: each worktree is handled on its own with
# the same landed-state rules and removal helper as a set member.
# Args: canonical_root workforests_abs branch force_dirty force_unlanded
_pnwf_cleanup_pn_update() {
  local canonical_root="$1" branch="$3" force_dirty="$4" force_unlanded="$5"
  local stamp="${branch#pn-update/}" updir="$2/.pn-update"
  local report_lines=() wt member repo canon primary status status_rc result removed reason tip
  local found=0
  for wt in "$updir"/*-"$stamp"; do
    [[ -e $wt ]] || continue
    found=1
    member=$(basename "$wt")
    repo="${member%-"$stamp"}"
    canon="$canonical_root/$repo"
    primary=$(pnwf_resolve_primary_branch "$canon") ||
      die "could not resolve primary branch for '$repo'"
    status_rc=0
    status=$(pnwf_landed_state "$canon" "$branch" "$primary") || status_rc=$?
    [[ $status_rc -eq 0 ]] || die "could not resolve landed status for '$repo' (rc=$status_rc)"
    case "$status" in
    absent)
      git -C "$canon" worktree remove --force "$wt" >/dev/null 2>&1 || true
      if [[ -e $wt ]]; then
        report_lines+=("$member	kept	branch absent and the worktree could not be removed")
      else
        report_lines+=("$member	removed	branch absent; leftover worktree removed")
      fi
      continue
      ;;
    landed-equivalent)
      tip=$(git -C "$canon" rev-parse --verify -q "refs/heads/$branch") ||
        die "could not read the tip of '$branch' in $canon"
      result=$(_pnwf_cleanup_remove_member "$updir" "$member" "$canon" "$branch" "$primary" "$force_dirty" "0" "$tip")
      ;;
    landed)
      result=$(_pnwf_cleanup_remove_member "$updir" "$member" "$canon" "$branch" "$primary" "$force_dirty" "0")
      ;;
    *)
      if [[ $force_unlanded -eq 1 ]]; then
        result=$(_pnwf_cleanup_remove_member "$updir" "$member" "$canon" "$branch" "$primary" "$force_dirty" "1")
      else
        report_lines+=("$member	kept	not yet landed in $primary; rerun with --force-unlanded-branch-removal to remove anyway (add --force-dirty-worktree-removal too if its worktree is dirty)")
        continue
      fi
      ;;
    esac
    removed="${result%%$'\t'*}"
    reason="${result#*$'\t'}"
    if [[ $removed -eq 1 ]]; then
      report_lines+=("$member	removed	$reason")
    else
      report_lines+=("$member	kept	$reason")
    fi
  done
  [[ $found -eq 1 ]] || die "no pn-update worktrees found for '$branch' under $updir"
  printf '%s\n' "${report_lines[@]}"
}

cmd_cleanup() {
  local branch="" force_dirty=0 force_unlanded=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --force-dirty-worktree-removal)
      force_dirty=1
      ;;
    --force-unlanded-branch-removal)
      force_unlanded=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf cleanup <branch> [--force-dirty-worktree-removal] [--force-unlanded-branch-removal]

Best-effort teardown of <branch>'s set, from the canonical clone on each
member's primary branch. Per member (enumerated from the SET's own
pn-workspace.lock.json — subset-aware):
  - branch absent      already landed/removed elsewhere; nothing to do.
  - landed (ancestor)  remove worktree + branch via `wtdone` (never `git
                       branch -d` AS the landed-test itself — it never runs
                       before `git merge-base --is-ancestor` has confirmed
                       landed). `wtdone` refuses only if a process on its
                       blocking allow-list (claude, git, shells, python,
                       editors, go, nix) is still anchored inside the
                       worktree; other anchored processes (a language
                       server, `caffeinate`) are ignored. pnwf has no
                       liveness check of its own: the guard, its list and
                       its override (WTDONE_BLOCKING_COMMANDS) are wtdone's.
  - landed-equivalent  the branch is NOT an ancestor but is patch-equivalent
                       to primary (`git cherry` prints no + line AND the
                       branch has no merge commit): rebased and already
                       landed. Same removal as an ancestor member, except the
                       branch is deleted by compare-and-swap on the tip sha
                       recorded when it was judged landed (`git update-ref
                       -d`; a moved tip keeps the branch). Removed ONLY when
                       every other member is landed, landed-equivalent or
                       absent; if any member is not landed, the WHOLE set is
                       kept and the report names that member. pnwf knows
                       nothing about beads: whether the work's bead is closed
                       is the caller's check. Accepted limits: a
                       squash-merged branch shows + and stays kept; a patch
                       landed and later reverted on primary is still
                       equivalent.
  - not landed         kept by default (incl. pull-request repos); report
                       names the two force flags.
Processes EVERY member and never aborts on one un-removable repo — the
overall exit code reflects tool success, not how many repos were kept.
The set directory itself is removed (via `pn workspace workforest remove`)
only when nothing was kept; otherwise it is left in place and reported.

--force-dirty-worktree-removal   force `git worktree remove` on a dirty
                                  worktree (landed or forced-unlanded).
--force-unlanded-branch-removal  remove worktree + `git branch -D` for a
                                  member that is neither landed nor
                                  landed-equivalent; it applies to EVERY such
                                  member with no patch-equivalence check, so
                                  prefer the landed-equivalent route above.
HELP
      exit 0
      ;;
    --*)
      die_usage "cleanup: unknown argument: $1"
      ;;
    *)
      [[ -z $branch ]] || die_usage "cleanup: unexpected extra argument: $1"
      branch="$1"
      ;;
    esac
    shift
  done
  [[ -n $branch ]] || die_usage "cleanup: <branch> is required"

  local resolved canonical_root setdir lock_file
  resolved=$(_pnwf_resolve_set_dir "$branch")
  canonical_root="${resolved%%$'\t'*}"
  setdir="${resolved#*$'\t'}"
  lock_file="$setdir/pn-workspace.lock.json"
  # `pn workspace update` leaves per-repo worktrees at
  # <workforests_dir>/.pn-update/<repo>-<stamp> on branch pn-update/<stamp>,
  # with no set directory and no set lock file; tear those down per worktree.
  if [[ ! -f $lock_file && $branch == pn-update/* ]]; then
    _pnwf_cleanup_pn_update "$canonical_root" "${setdir%/"$branch"}" "$branch" "$force_dirty" "$force_unlanded"
    return 0
  fi
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")
  [[ ${#members[@]} -gt 0 ]] || die "no members found in $lock_file"

  local any_kept=0
  local report_lines=()

  local member member_canonical primary status_rc status result removed reason

  # Pre-pass: a patch-equivalent member is removed only when no member of the
  # set is plainly not landed (unless --force-unlanded-branch-removal already
  # accepted that). Otherwise the whole set is kept and the report names the
  # blocking member.
  local blocker=""
  if [[ $force_unlanded -ne 1 ]]; then
    for member in "${members[@]}"; do
      member_canonical="$canonical_root/$member"
      primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
        die "could not resolve primary branch for member '$member'"
      status_rc=0
      status=$(pnwf_landed_state "$member_canonical" "$branch" "$primary") || status_rc=$?
      if [[ $status_rc -ne 0 ]]; then
        die "could not resolve landed status for member '$member' (rc=$status_rc)"
      fi
      if [[ $status == "not-landed" ]]; then
        blocker="$member"
        break
      fi
    done
  fi

  for member in "${members[@]}"; do
    member_canonical="$canonical_root/$member"

    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"

    status_rc=0
    status=$(pnwf_landed_state "$member_canonical" "$branch" "$primary") || status_rc=$?
    if [[ $status_rc -ne 0 ]]; then
      die "could not resolve landed status for member '$member' (rc=$status_rc)"
    fi

    case "$status" in
    landed-equivalent)
      if [[ -n $blocker ]]; then
        any_kept=1
        report_lines+=("$member	kept	patch-equivalent to $primary, but set member '$blocker' is not landed, so the whole set is kept")
      else
        local tip
        tip=$(git -C "$member_canonical" rev-parse --verify -q "refs/heads/$branch") ||
          die "could not read the tip of '$branch' in $member_canonical"
        result=$(_pnwf_cleanup_remove_member "$setdir" "$member" "$member_canonical" "$branch" "$primary" "$force_dirty" "0" "$tip")
        removed="${result%%$'\t'*}"
        reason="${result#*$'\t'}"
        if [[ $removed -eq 1 ]]; then
          report_lines+=("$member	removed	$reason")
        else
          any_kept=1
          report_lines+=("$member	kept	$reason")
        fi
      fi
      ;;
    absent)
      if pnwf_worktree_present "$setdir" "$member"; then
        result=$(_pnwf_cleanup_remove_parked "$setdir" "$member" "$member_canonical" "$primary" "$force_dirty")
        removed="${result%%$'\t'*}"
        reason="${result#*$'\t'}"
        if [[ $removed -eq 1 ]]; then
          report_lines+=("$member	removed	$reason")
        else
          any_kept=1
          report_lines+=("$member	kept	$reason")
        fi
      else
        report_lines+=("$member	landed	branch '$branch' not found in $member_canonical (already landed/removed)")
      fi
      ;;
    landed)
      result=$(_pnwf_cleanup_remove_member "$setdir" "$member" "$member_canonical" "$branch" "$primary" "$force_dirty" "0")
      removed="${result%%$'\t'*}"
      reason="${result#*$'\t'}"
      if [[ $removed -eq 1 ]]; then
        report_lines+=("$member	removed	$reason")
      else
        any_kept=1
        report_lines+=("$member	kept	$reason")
      fi
      ;;
    not-landed)
      if [[ $force_unlanded -eq 1 ]]; then
        result=$(_pnwf_cleanup_remove_member "$setdir" "$member" "$member_canonical" "$branch" "$primary" "$force_dirty" "1")
        removed="${result%%$'\t'*}"
        reason="${result#*$'\t'}"
        if [[ $removed -eq 1 ]]; then
          report_lines+=("$member	removed	$reason")
        else
          any_kept=1
          report_lines+=("$member	kept	$reason")
        fi
      else
        any_kept=1
        local ahead ahead_rc=0
        ahead=$(pnwf_ahead_of_primary "$member_canonical" "$branch" "$primary") || ahead_rc=$?
        if [[ $ahead_rc -ne 0 ]]; then
          die "could not compute ahead-of-primary for member '$member' (rc=$ahead_rc)"
        fi
        report_lines+=("$member	kept	$ahead commit(s) ahead of $primary, not yet landed; rerun with --force-unlanded-branch-removal to remove anyway (add --force-dirty-worktree-removal too if its worktree is dirty)")
      fi
      ;;
    esac
  done

  if [[ $any_kept -eq 0 ]]; then
    local rm_rc=0 rm_out
    rm_out=$(env -u PN_WORKSPACE_ROOT PN_WORKSPACE_ROOT="$canonical_root" pn workspace workforest remove "$branch" 2>&1) || rm_rc=$?
    if [[ $rm_rc -ne 0 ]]; then
      report_lines+=("(set)	kept	pn workspace workforest remove failed (rc=$rm_rc): $rm_out")
    else
      report_lines+=("(set)	removed	set directory removed: $setdir")
    fi
  else
    report_lines+=("(set)	kept	set directory left in place (at least one member is still kept): $setdir")
  fi

  printf '%s\n' "${report_lines[@]}"
}

# Shared by sync-fetch and publish-canonical (bd tc-3rz5o). Args: root
# canonical_root member... ; dies 11 if any canonical is ahead AND behind.
_pnwf_divergence_preflight() {
  local root="$1" canonical_root="$2"
  shift 2
  local members=("$@")
  local div_report=() any_ahead_and_behind=0
  local member member_canonical primary div_line div_state div_detail
  for member in "${members[@]}"; do
    pnwf_worktree_present "$root" "$member" || continue

    member_canonical="$canonical_root/$member"
    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"

    # Only state (1st field) and detail (last field) are needed here -- the
    # ahead/behind/merge-base fields in between are already folded into
    # detail's own wording (see pnwf_canonical_divergence's header), so
    # extracting them separately here would be dead assignments.
    div_line=$(pnwf_canonical_divergence "$member_canonical" "$primary")
    div_state="${div_line%%$'\t'*}"
    div_detail="${div_line##*$'\t'}"
    div_report+=("$member	$div_state	$div_detail")
    if [[ $div_state == "ahead-and-behind" ]]; then
      any_ahead_and_behind=1
    fi
  done

  if [[ $any_ahead_and_behind -eq 1 ]]; then
    die "sync-fetch: stopped BEFORE touching ANY member -- at least one member's CANONICAL clone is BOTH ahead of AND behind 'origin/<primary>', so a plain push is impossible there (git rejects it non-fast-forward by construction) and reconciling it needs a HUMAN rebase/merge decision: pnwf will NOT reset, check out, stash, or rebase the canonical clone on its own (R-3/R-8). Divergence for every present member (member, state, detail):
$(printf '%s\n' "${div_report[@]}")
Resolve the ahead-and-behind member(s) by hand in their own canonical clone (e.g. 'git -C <canonical> log --oneline <primary>...origin/<primary>' to see both sides, decide how to reconcile -- typically rebasing local <primary> onto 'origin/<primary>' and pushing the result -- then push it yourself), then re-run 'pnwf sync-fetch'. Nothing was pushed, fetched, or rebased for ANY member." "11"
  fi
}

# Publishes one member's canonical primary if ahead; dies with the per-cause
# exit code (8/9/10) on failure. Shared by sync-fetch and publish-canonical.
_pnwf_publish_member_canonical() {
  local member="$1" member_canonical="$2" primary="$3"
  local push_rc=0
  pnwf_push_canonical_primary_if_ahead "$member_canonical" "$primary" || push_rc=$?
  case "$push_rc" in
  0) : ;;
  2)
    die "sync-fetch: stopped on member '$member' -- its CANONICAL clone ($member_canonical) is not in the steady state required before publishing its unpushed commits (must be confirmed as a working-tree root, checked out on '$primary', and clean). This is a Tier R anomaly (R-3/R-8): pnwf will NOT reset, check out, or stash the canonical clone to fix it -- see the diagnostic above for which check failed. Inspect 'git -C $member_canonical status' and 'git -C $member_canonical rev-parse --abbrev-ref HEAD', resolve it by hand, then re-run 'pnwf sync-fetch'. Nothing was pushed and nothing was fetched/rebased for this member." "8"
    ;;
  3)
    die "sync-fetch: stopped on member '$member' -- whether its canonical clone's '$primary' ($member_canonical) is ahead of 'origin/$primary' could not be determined ('origin' is configured there but 'origin/$primary' does not resolve -- it may never have been fetched, or '$primary' may never have been published under this name). Nothing was pushed and nothing was fetched/rebased for this member. Run 'git -C $member_canonical fetch origin' to establish it, then re-run 'pnwf sync-fetch'." "9"
    ;;
  4)
    die "sync-fetch: stopped on member '$member' -- publishing its canonical clone's '$primary' ($member_canonical) to origin failed (see git's own message above); nothing was fetched/rebased for this member. The pre-flight sweep above already confirmed this member's canonical was ahead-ONLY (not also behind) using its local knowledge of 'origin/$primary', so a non-fast-forward rejection here means a peer's push landed in the narrow window since -- a genuine, RETRYABLE race, distinct from the ahead-and-behind case (exit 11): fetch and inspect (e.g. 'git -C $member_canonical fetch origin && git -C $member_canonical status') before retrying; other causes (auth, network) need their own fix. Re-run 'pnwf sync-fetch' once resolved." "10"
    ;;
  *)
    die "sync-fetch: stopped on member '$member' -- pnwf_push_canonical_primary_if_ahead returned the UNRECOGNISED code $push_rc for canonical clone $member_canonical, so this subcommand cannot say which check stopped it; inspect 'git -C $member_canonical status' rather than acting on a guessed cause." "$push_rc"
    ;;
  esac
}

# Publishes every present member's canonical primary to origin if ahead -- the
# publish half of sync-fetch split out (bd tc-3rz5o) so the MAIN session can
# run it in the background: a slow pre-push hook can outlast the 600000 ms
# foreground ceiling a pnwf-runner subagent is bound by.
cmd_publish_canonical() {
  local require_set=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf publish-canonical [--set]

Runs sync-fetch's PRE-FLIGHT divergence sweep (exit 11 if any member's
canonical clone is both ahead of AND behind origin/<primary>), then, per
present member in topo order, pushes the member's CANONICAL clone's primary
branch to origin if it is locally ahead (never --force; a no-op when not
ahead or when there is no remote). Nothing is fetched or rebased.

This is exactly sync-fetch's publish step, runnable on its own so a caller
that survives long commands (the main session, in the background) can absorb
a slow pre-push hook; follow it with 'pnwf sync-fetch --no-publish --set'.
Exit codes are sync-fetch's: 8 canonical anomaly, 9 ahead-status unknown,
10 push failed, 11 ahead-and-behind, 13 --set guard.

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "publish-canonical: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest root canonical_root lock_file
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  root=$(printf '%s' "$info" | jq -r '.root')
  canonical_root=$(printf '%s' "$info" | jq -r '.canonical_root')

  _pnwf_require_set_guard publish-canonical "$require_set" "$in_workforest" "$root"

  lock_file="$root/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")
  [[ ${#members[@]} -gt 0 ]] || die "no members found in $lock_file"

  _pnwf_divergence_preflight "$root" "$canonical_root" "${members[@]}"

  local member member_canonical primary
  for member in "${members[@]}"; do
    pnwf_worktree_present "$root" "$member" || continue
    member_canonical="$canonical_root/$member"
    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"
    _pnwf_publish_member_canonical "$member" "$member_canonical" "$primary"
  done
}

# Mutating WORK-recipe helper (task 5) -- unlike resolve/repos/stage/
# fork-preflight/land-plan/cleanup/status above, this one changes each
# member's branch tip (git fetch + rebase), so it is deliberately NOT
# idempotent-safe the way the read-only probes are: re-running it after a
# stop-and-report resumes exactly where the agent left off (§5 -- WORK-time
# conflicts are the expected case for sync).
cmd_sync_fetch() {
  local require_set=0 no_publish=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    --no-publish)
      no_publish=1
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf sync-fetch [--set] [--no-publish]

--no-publish: skip step 0 (the canonical push); a member whose canonical is
still ahead of origin is then refused (exit 14) instead of rebased. Pair it
with a prior 'pnwf publish-canonical --set' (bd tc-3rz5o).

PRE-FLIGHT (bd tc-p08nv): before touching ANY member, probes every present
member's CANONICAL clone divergence against 'origin/<primary>' (read-only --
no push, fetch, or rebase). If ANY member's canonical is BOTH ahead of AND
behind 'origin/<primary>', a plain push is impossible there by construction
(git rejects it non-fast-forward every time) and reconciling it needs a
HUMAN rebase/merge decision (R-3/R-8: pnwf never auto-rebases the canonical
clone) -- so this halts the WHOLE run immediately (exit 11, see below),
reporting every present member's divergence state (ahead/behind counts,
merge-base) in one table, before anything is pushed, fetched, or rebased for
ANY member. This is what lets the operator see "member X is 19/77, everything
else is clean" in one report instead of discovering it mid-walk, with earlier
members already mutated and later members never even examined (the routine
drain-lands-locally-plus-peer-pushes state -- see the bead for the full
incident). A member whose divergence is merely ahead-only, or indeterminate,
or clean, does not trigger this halt; only ahead-and-behind does.

Once the pre-flight passes (no member is ahead-and-behind), for each member
of the resolved workspace's own lock, in topo order (an absent worktree --
already landed/cleaned up elsewhere -- is skipped):

  0. PUBLISH: if the member's CANONICAL clone's local primary branch is
     ahead of origin (locally landed, unpushed commits), push it to origin
     BEFORE anything below runs (bd pg2-xl9ez) -- see codes 8/9/10. A
     canonical that is not ahead (the common case) is untouched: no push, no
     extra output, no extra network call. This prevents step 2's rebase from
     replaying canonical's unpushed commits onto origin with new shas, which
     would otherwise diverge canonical's history from the member branch's at
     the sha level `git merge --ff-only` checks at land time.
  1. refuse the member outright if its working tree is DIRTY (see 6/7);
  2. else `git fetch origin`, then attempt to rebase the member's current
     branch onto the remote primary (origin/<primary>, resolved via
     integrate-branch-support).

The dirtiness PRE-CHECK (step 1) is pnwf's own, and it is load-bearing rather
than a courtesy: `git rebase` refuses on a dirty tree only while
`rebase.autoStash` is OFF. With it ON, git stashes, rebases, pops -- and
reports SUCCESS even when that pop CONFLICTS (verified git 2.54: both
"Applying autostash resulted in conflicts" and "Successfully rebased", exit
0, tree left at `UU <file>` with an orphaned autostash). Without the
pre-check a dirty member is therefore reported as a clean pass while its
worktree holds unresolved conflicts, and case 4 below cannot catch it
because git never refused anything.

Stops on the FIRST failure, reporting which member and worktree/canonical
path stopped it, then exits non-zero WITH THE EXIT CODE THAT IDENTIFIES THE
CASE. Recovery is agent-owned and depends on which step failed and, for a
failed rebase, on whether a rebase is actually in progress afterwards:
  12 fetch failed        check the remote/network/auth, then re-run `pnwf
                          sync-fetch` -- no rebase was started.
  3  rebase mid-way      a conflict left the worktree mid-rebase: resolve
                          it there, run `git rebase --continue`, then
                          re-run `pnwf sync-fetch`.
  4  rebase REFUSED      the rebase never started, so NOTHING is mid-rebase
                          -- there is nothing to resolve and nothing to
                          continue. A dirty worktree is NOT a cause here
                          (that is 6): what reaches this code is a refusal
                          on a CLEAN tree -- an origin/<primary> that does
                          not resolve (an unborn HEAD reads the same way),
                          or a `pre-rebase` hook veto. Read git's own
                          message in that worktree, fix the cause it names,
                          then re-run `pnwf sync-fetch`.
  5  indeterminate       the rebase failed and whether one is in progress
                          could not be read, so NO recovery is asserted:
                          inspect the worktree first.
  6  member DIRTY        the pre-check found uncommitted changes (tracked
                          or untracked), so NOTHING was attempted -- no
                          fetch, no rebase, and nothing is mid-rebase:
                          commit or stash that work in the reported
                          worktree, then re-run `pnwf sync-fetch`.
  7  dirtiness unknown   the pre-check could not read the member's working
                          tree state (e.g. the path exists but is not a git
                          repo), so whether a rebase is safe to attempt is
                          unknown and NO recovery is asserted: inspect the
                          member first.
  8  canonical anomaly   the member's CANONICAL clone is not confirmed as a
                          working-tree root, or is off its primary branch,
                          or is dirty -- a Tier R anomaly (R-3/R-8). NOTHING
                          was pushed and nothing was fetched/rebased for
                          this member. Inspect and resolve the canonical
                          clone by hand, then re-run `pnwf sync-fetch`.
  9  ahead status        whether the member's CANONICAL clone's primary is
     unknown             ahead of origin could not be determined ('origin'
                          is configured but 'origin/<primary>' does not
                          resolve there). Nothing was pushed or
                          fetched/rebased for this member: fetch origin in
                          the canonical clone to establish it, then re-run.
  10 canonical push      publishing the member's CANONICAL clone's primary
     failed              to origin failed (rejected non-fast-forward, auth,
                          network -- git's own message is above). Nothing
                          was fetched/rebased for this member: reconcile the
                          canonical clone, then re-run `pnwf sync-fetch`.
                          This is the RETRYABLE ahead-only push race: the
                          pre-flight above found this member's canonical
                          ahead-only (not also behind) using its local
                          knowledge of 'origin/<primary>', and a peer's push
                          landed in the narrow window before this attempt.
  11 ahead-and-behind,   the PRE-FLIGHT above found at least one member's
     push impossible     CANONICAL clone both ahead of AND behind
                          'origin/<primary>' -- see its own message (printed
                          before this subcommand runs anything else) for the
                          per-member ahead/behind counts and merge-base.
                          NOTHING was pushed, fetched, or rebased for ANY
                          member. A plain push is impossible by construction;
                          reconciling it needs a HUMAN rebase/merge decision
                          in the named canonical clone(s) -- pnwf will not
                          auto-rebase them (R-3/R-8). Re-run `pnwf sync-fetch`
                          once reconciled.
Exits 0 once every member has fetched and rebased clean.

This is a MUTATING WORK-recipe helper, not a read-only probe like
resolve/repos/stage/etc. -- it changes each member's branch tip, and may
also advance the member's CANONICAL clone's primary branch on origin (step
0 above; never --force).

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "sync-fetch: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest root canonical_root lock_file
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  root=$(printf '%s' "$info" | jq -r '.root')
  canonical_root=$(printf '%s' "$info" | jq -r '.canonical_root')

  _pnwf_require_set_guard sync-fetch "$require_set" "$in_workforest" "$root"

  lock_file="$root/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")
  [[ ${#members[@]} -gt 0 ]] || die "no members found in $lock_file"

  # --- PRE-FLIGHT: ahead-and-behind divergence sweep (bd tc-p08nv) ---------
  # Probe every PRESENT member's CANONICAL clone divergence against
  # 'origin/<primary>' -- read-only (pnwf_canonical_divergence never pushes,
  # fetches, or rebases; it only inspects existing refs) -- BEFORE the
  # mutating loop below touches ANY member. This is what lets an
  # ahead-and-behind canonical be detected and reported for every affected
  # member up front, rather than the prior behavior of walking the topo
  # order and halting on whichever member happened to be first, having
  # already pushed/fetched/rebased earlier members while every LATER member
  # went completely unreported (bd tc-p08nv's observed incident).
  #
  # An ahead-and-behind canonical's plain `git push` is impossible by
  # construction (git rejects it non-fast-forward every time) and
  # reconciling it needs a HUMAN rebase/merge decision -- R-3/R-8 forbid
  # pnwf from making that decision itself. So finding even ONE
  # ahead-and-behind member here halts the WHOLE run before anything is
  # touched, with one report line per member naming its divergence state and
  # detail (ahead/behind counts, merge-base for the ahead-and-behind ones) so
  # the operator can act on the whole picture at once.
  #
  # A member classified "indeterminate" here (ahead status unknown -- its own
  # detail explains why) does NOT itself trigger this halt: it is reported in
  # the table, but is not ahead-and-behind, and the existing per-member push
  # pre-step below independently re-establishes and fails closed on it
  # (unchanged, its own code-9 sentinel) when the mutating loop reaches that
  # member. Only a POSITIVELY-confirmed ahead-and-behind state halts here.
  _pnwf_divergence_preflight "$root" "$canonical_root" "${members[@]}"

  local member member_canonical primary
  local member_setpath rc
  for member in "${members[@]}"; do
    # Skip an absent worktree, consistent with every other member-iterating
    # subcommand (cmd_land_plan, cmd_stage, pnwf_classify_member): a re-run
    # after some members were already landed/cleaned up elsewhere (the
    # documented recovery path, and any other partial-set state) must skip
    # them rather than mutate a directory that no longer exists.
    pnwf_worktree_present "$root" "$member" || continue

    member_setpath="$root/$member"
    member_canonical="$canonical_root/$member"

    primary=$(pnwf_resolve_primary_branch "$member_canonical") ||
      die "could not resolve primary branch for member '$member'"

    # PREVENTION step for bd pg2-xl9ez, on the member's CANONICAL clone --
    # a DIFFERENT directory than $member_setpath below. If canonical's local
    # <primary> is ahead of origin (locally landed, unpushed commits),
    # publish it BEFORE the fetch+rebase below ever runs: that fetch+rebase
    # rebases $member_setpath onto origin/<primary>, and if canonical were
    # ahead when it ran, those commits would get replayed onto origin with
    # NEW shas -- diverging canonical's old-sha history from the member
    # branch's new-sha one at the sha level `git merge --ff-only` checks at
    # land time, which is exactly the hazard this bead exists to close. The
    # common case (canonical NOT ahead) is a silent no-op: no push, no extra
    # output, no extra network call beyond the guarded checks themselves.
    #
    # Guarded (never a bare call), same discipline as pnwf_fetch_and_rebase
    # below: every sentinel this function documents is enumerated explicitly,
    # `*)` asserts NO cause, and the exit code it maps to is chosen to NOT
    # collide with pnwf_fetch_and_rebase's own 2-7 range below (this
    # subcommand's exit-code contract is per-cause across BOTH steps).
    if [[ $no_publish -eq 1 ]]; then
      # --no-publish: the caller already ran `pnwf publish-canonical` (tc-3rz5o).
      # Rebasing while canonical is still ahead would replay its unpushed
      # commits with new shas (the pg2-xl9ez hazard), so refuse instead.
      local nd_line nd_state
      nd_line=$(pnwf_canonical_divergence "$member_canonical" "$primary")
      nd_state="${nd_line%%$'\t'*}"
      if [[ $nd_state == "ahead-only" || $nd_state == "ahead-and-behind" ]]; then
        die "sync-fetch: stopped on member '$member' -- --no-publish was given but its CANONICAL clone ($member_canonical) is still ahead of 'origin/$primary' (unpublished). Run 'pnwf publish-canonical --set' first (it may be run in the background), then re-run 'pnwf sync-fetch --no-publish'. Nothing was fetched/rebased for this member." "14"
      fi
    else
      _pnwf_publish_member_canonical "$member" "$member_canonical" "$primary"
    fi

    # Guarded (never a bare call): a dirtiness refusal, a fetch failure, or
    # any rebase failure exits nonzero, and MUST NOT abort this loop via
    # errexit before the step-appropriate hand-off message below gets a
    # chance to print.
    #
    # EVERY sentinel pnwf_fetch_and_rebase documents is enumerated
    # EXPLICITLY, and `*)` asserts NO cause at all. A catch-all that claimed
    # one specific cause is precisely how the refused-rebase case (4) came to
    # be reported as a mid-rebase conflict, handing the operator a `git rebase
    # --continue` for a rebase that had never started (bd pg2-k3s0x). A new
    # sentinel added to the library must therefore surface here as an honest
    # "unrecognised", never as a guess.
    rc=0
    pnwf_fetch_and_rebase "$member_setpath" "$primary" || rc=$?
    case "$rc" in
    0) : ;;
    2)
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- 'git fetch origin' failed there; check the remote/network/auth, then re-run 'pnwf sync-fetch'" 12
      ;;
    3)
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- a rebase conflict left it mid-rebase; resolve it there, run 'git -C $member_setpath rebase --continue', then re-run 'pnwf sync-fetch'" "$rc"
      ;;
    4)
      # This message deliberately does NOT spell out the mid-rebase command,
      # even to say it would be wrong: consumers (the pnwf-runner agent)
      # classify this stderr, so naming it here is a string a naive matcher
      # would key on and re-emit as a rebase-conflict hand-off.
      #
      # It also no longer names a dirty worktree as the cause. With
      # `rebase.autoStash` on, a dirty tree does not make git refuse AT ALL
      # (it autostashes and reports success), and the pre-check now stops
      # that case earlier as 6 -- so "commit or stash" was advice for a stop
      # that would not occur while the real hazard passed silently
      # (bd pg2-lgzcg). What genuinely reaches 4 refuses on a CLEAN tree, and
      # git's own message in that worktree names which: an origin/<primary>
      # that does not resolve, or a `pre-rebase` hook veto.
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- 'git rebase' was REFUSED and never started, so NO rebase is in progress there: nothing to resolve and nothing to continue; its working tree was checked and is CLEAN, so the cause is git's own refusal (an unresolvable 'origin/$primary', or a 'pre-rebase' hook veto) -- read git's message above, fix what it names, then re-run 'pnwf sync-fetch'" "$rc"
      ;;
    5)
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- 'git rebase' failed AND whether a rebase is in progress there could not be determined, so no recovery is asserted; inspect 'git -C $member_setpath status' before re-running 'pnwf sync-fetch'" "$rc"
      ;;
    6)
      # Same drafting rule as 4 above -- and it binds harder here, because
      # THIS is the case whose recovery is "commit or stash": the mid-rebase
      # command is not named at all, not even to say it does not apply. The
      # runner classifies this stderr, and a matcher keying on the string
      # would re-emit a rebase-conflict hand-off for a member where no rebase
      # was ever started. Nothing here decides the fate of that work either:
      # pnwf did not create it, so it is not pnwf's to stash, commit, or
      # discard.
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- its working tree has UNCOMMITTED CHANGES, so NOTHING was attempted there (no fetch, no rebase): inspect 'git -C $member_setpath status' and commit or stash that work, then re-run 'pnwf sync-fetch'. pnwf checks this itself because git would not reliably stop: with 'rebase.autoStash' enabled it stashes, rebases and pops, reporting success even when that pop conflicts" "$rc"
      ;;
    7)
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- whether its working tree has uncommitted changes could not be determined, so no rebase was attempted and no recovery is asserted; the path exists but may not be a git repo, so inspect it (e.g. 'git -C $member_setpath status') before re-running 'pnwf sync-fetch'" "$rc"
      ;;
    *)
      die "sync-fetch: stopped on member '$member' (worktree: $member_setpath) -- pnwf_fetch_and_rebase returned the UNRECOGNISED code $rc, so this subcommand cannot say which step stopped it or what to recover; inspect 'git -C $member_setpath status' rather than acting on a guessed cause" "$rc"
      ;;
    esac
  done
}

# Mutating WORK-recipe helper (the /pn-workspace-update recipe) -- like
# cmd_sync_fetch above (and unlike the read-only probes), this one MUTATES
# each member in place: it shells `pn workspace update --in-place --scope
# <scope>` once, which relocks per scope (default flake): siblings = only the
# workspace-sibling inputs; flake = every flake input of every repo, per-package
# locks untouched; full = flake plus each repo's update-locks.sh per-package
# steps. Where sync-fetch fetches+rebases each member, update-relock
# relocks each member in place. Like sync-fetch it is deliberately NOT
# idempotent-safe the way the read-only probes are: re-running it after a
# stop-and-report resumes the relock where it left off (a partially-relocked
# set is the expected re-entry case).
cmd_update_relock() {
  local require_set=0 scope=flake
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --set)
      require_set=1
      ;;
    --scope)
      [[ $# -ge 2 ]] || die_usage "update-relock: --scope needs a value (siblings|flake|full)"
      scope="$2"
      case "$scope" in
      siblings | flake | full) : ;;
      *) die_usage "update-relock: unknown --scope '$scope' (use siblings, flake or full)" ;;
      esac
      shift
      ;;
    -h | --help)
      cat <<'HELP'
Usage: pnwf update-relock [--set] [--scope siblings|flake|full]

Relock every member of the resolved workspace's own lock IN PLACE, by
shelling `pn workspace update --in-place --scope <scope>` once for the whole
set. This is the MUTATING WORK-recipe for /pn-workspace-update, parallel to
`sync-fetch` for /pn-workspace-sync.

--scope (default flake):
  siblings  relock only workspace-sibling inputs
  flake     relock every flake input of every repo; per-package locks (Go
            modules, uv, npm, nvfetcher, Homebrew, action pins) are untouched
  full      flake, plus each repo's update-locks.sh per-package steps

pn runs with PN_TRACE_HINT=1; when pn prints a `trace: <id>` line, update-relock
prints `update-relock: trace <id>` (success or failure) so the run can be
explained with `pn workspace explain <id>`. A full-scope relock whose flake
update failed after one retry prints `update-relock: warning: <repo>: flake
relock failed (update-locks.sh commits kept)` (or `(flake inputs not moved)`
for a repo without update-locks.sh) and does not change the exit status.

Pre-flight, per present member (an absent worktree -- already landed/cleaned
up elsewhere -- is skipped):
  no-remote-write  the member branch MUST NOT have an upstream. `pn workspace
                   update --in-place` `git push`es any member that has one; a
                   /pn-workspace-update set branch must be unpushed, so a
                   configured upstream is refused (non-zero) rather than
                   pushed to origin. This invariant is what guarantees the
                   relock performs NO remote write -- so it FAILS CLOSED: a
                   member whose git state cannot be read (e.g. the path exists
                   but is not a git worktree root) is refused too, because
                   "could not tell" is not the required state. That refusal
                   asserts NOTHING about the member's contents: it does not
                   call it dirty and does not blame a prior relock.
  clean            the member worktree MUST have no tracked changes (staged
                   or unstaged; untracked are ignored, matching pn's own
                   isDirty). A dirty tree is refused so it is inspected, not
                   relocked over -- a prior failed relock is one possible
                   source, not an established cause. If the cleanliness probe
                   itself cannot run in a confirmed worktree, that is reported
                   as its own, cause-free indeterminate refusal, never as
                   dirtiness.

Then runs `env -u PN_WORKSPACE_ROOT pn workspace update --in-place` from the
set (PN_WORKSPACE_ROOT is cleared so a stale inherited value cannot redirect
the relock onto the canonical clones, where the primary branch HAS an
upstream and would be pushed). pn's output (combined stdout and stderr,
including its per-repo `--== update <name> ==--` banners) is streamed LIVE
on pnwf's stdout while pn runs, and is also captured for the failure tail and
the skip backstop. On a non-zero exit it prints a tail of the
relock output and stops; re-run `pnwf update-relock` after resolving the
reported problem.

As a backstop, even on a zero exit it refuses to report success if the relock
output shows any member was skipped (dirty / working-tree-check failure): a
skipped member means the relock is INCOMPLETE, and a landed+published
incomplete relock defeats the atomic-update purpose.

This is a MUTATING WORK-recipe helper, not a read-only probe like
resolve/repos/stage/etc. -- it relocks each member in place.

--set: exit non-zero unless the resolved workspace is inside a set.
HELP
      exit 0
      ;;
    *)
      die_usage "update-relock: unknown argument: $1"
      ;;
    esac
    shift
  done

  local info in_workforest root lock_file
  info=$(_pnwf_info_json) || die "'pn workspace info --json' failed"
  in_workforest=$(printf '%s' "$info" | jq -r '.in_workforest')
  root=$(printf '%s' "$info" | jq -r '.root')

  _pnwf_require_set_guard update-relock "$require_set" "$in_workforest" "$root"

  lock_file="$root/pn-workspace.lock.json"
  [[ -f $lock_file ]] || die "lock file not found: $lock_file"

  local members=()
  mapfile -t members < <(pnwf_topo_order "$lock_file")
  [[ ${#members[@]} -gt 0 ]] || die "no members found in $lock_file"

  # PRE-FLIGHT: BEFORE any mutation, guarantee the relock performs NO remote
  # write and starts from a clean tree in every present member. An absent
  # worktree is skipped, consistent with sync-fetch / every other member-
  # iterating subcommand.
  local member member_setpath upstream_line upstream_state upstream_detail upstream_rc dirty_rc
  for member in "${members[@]}"; do
    pnwf_worktree_present "$root" "$member" || continue
    member_setpath="$root/$member"

    # NO-REMOTE-WRITE guard, and it FAILS CLOSED. An upstream means
    # `pn workspace update --in-place` would `git push` this member to origin
    # (see pn's updateInPlace hasUpstream->push path), and a
    # /pn-workspace-update set branch must be unpushed -- so this guard is the
    # thing that makes the relock's "NO remote write" claim true.
    #
    # A guard against a remote write MUST NOT treat "could not tell" as the
    # safe answer, and a bare `@{u}` rc cannot tell: rev-parse exits 128 both
    # for "no upstream configured" (the required state) AND for "not a git
    # repo" -- and `pnwf_worktree_present` above is a plain `-e` check, so a
    # path that exists and is not a repo DOES reach here. Reading any non-zero
    # rc as "no upstream" therefore waved through a member whose real state was
    # never learned, and if that member did have an upstream the relock could
    # push it: fail-OPEN on the one thing this guard exists to prevent
    # (bd pg2-deonn). `pnwf_upstream_state` confirms the repo FIRST and answers
    # a TRI-state; every state is enumerated below, `indeterminate` REFUSES,
    # and `*)` asserts NO cause -- the same discipline cmd_sync_fetch applies to
    # pnwf_fetch_and_rebase's sentinels (bd pg2-k3s0x / pg2-lgzcg).
    upstream_rc=0
    upstream_line=$(pnwf_upstream_state "$member_setpath") || upstream_rc=$?
    upstream_state=${upstream_line%%$'\t'*}
    upstream_detail=${upstream_line#*$'\t'}
    if [[ $upstream_rc -ne 0 ]]; then
      # Documented to always return 0, so a non-zero rc means the probe itself
      # broke -- which is INDETERMINATE, not "no upstream". Route it to the
      # catch-all rather than inventing an answer for it.
      upstream_state="probe-failed(rc=$upstream_rc)"
    fi
    case "$upstream_state" in
    no-upstream) : ;;
    has-upstream)
      die "update-relock: member '$member' has an upstream ('$upstream_detail'); an in-place relock would 'git push' it to origin -- refusing (a /pn-workspace-update set branch must be unpushed). Worktree: $member_setpath"
      ;;
    indeterminate)
      # Asserts NO cause about the member's CONTENTS: it is not called dirty
      # and no prior failed relock is implied -- neither was established, and
      # the cleanliness guard below is never reached for this member, so this
      # is the ONE diagnosis it gets.
      die "update-relock: member '$member' -- whether its branch has an upstream could NOT be determined ($upstream_detail), so the relock is refused: this guard prevents a REMOTE WRITE, so an unanswerable probe MUST fail CLOSED. Nothing is asserted about the member's contents. Inspect it (e.g. 'git -C $member_setpath status'), then re-run 'pnwf update-relock'. Worktree: $member_setpath"
      ;;
    *)
      die "update-relock: member '$member' -- the upstream probe returned the UNRECOGNISED state '$upstream_state', so whether an in-place relock would 'git push' it cannot be established; refusing (this guard fails CLOSED) rather than acting on a guessed cause. Inspect $member_setpath"
      ;;
    esac

    # CLEANLINESS guard: tracked changes only (unstaged or staged), ignoring
    # untracked -- `tracked-only` is pn's own isDirty, so pnwf refuses exactly
    # what pn would otherwise silently SKIP (leaving the relock incomplete).
    # That scope lives in pnwf_working_tree_dirty rather than in a local
    # `git diff --quiet` pair here: the local pair was a SECOND source of truth
    # for "is this member dirty", and it also collapsed the tri-state (rc 1 == a
    # diff exists vs rc 128 == the probe could not run) into one branch whose
    # message then asserted dirtiness either way (bd pg2-deonn).
    #
    # Guarded (never a bare call): "clean" is a non-zero return, which errexit
    # would otherwise turn into an abort. Reached only for a member whose repo
    # the guard above already CONFIRMED, so `*)` here is a status probe that
    # failed inside a real working tree (an unreadable index, a permissions
    # problem) -- still indeterminate, still no cause asserted.
    dirty_rc=0
    pnwf_working_tree_dirty "$member_setpath" tracked-only || dirty_rc=$?
    case "$dirty_rc" in
    0)
      die "update-relock: member '$member' worktree is dirty -- it has TRACKED changes, staged or unstaged ($member_setpath). pnwf does not know what left them (a prior failed relock is one possibility, not an established cause) -- inspect/reset it, then re-run 'pnwf update-relock'"
      ;;
    1) : ;;
    *)
      # Same drafting rule as cmd_sync_fetch's sentinels 4 and 6: the claims
      # this case does NOT make are absent outright, not present as negations.
      # Consumers classify this stderr -- /pn-workspace-update keys an update
      # halt's recovery on whether the message names dirty residue -- so
      # "not dirty" and "no prior failed relock" would be strings a naive
      # matcher keys on and re-emit as exactly the wrong recovery.
      die "update-relock: member '$member' -- whether its worktree holds uncommitted TRACKED changes could NOT be determined (probe rc=$dirty_rc), so the relock is refused and NO cause is asserted about its contents. Inspect it (e.g. 'git -C $member_setpath status'), then re-run 'pnwf update-relock'. Worktree: $member_setpath"
      ;;
    esac
  done

  # RELOCK: one `pn workspace update --in-place` for the whole set. cwd is the
  # set; PN_WORKSPACE_ROOT is UNSET (env -u) so pn resolves the set from cwd
  # rather than a stale inherited value that could point at the canonical
  # clones (where the primary branch HAS an upstream and would be pushed --
  # the exact remote write this recipe must never do). Do NOT cd elsewhere.
  #
  # Guarded (never bare): a non-zero exit MUST NOT abort via errexit before
  # the diagnostic below prints. Combined stdout+stderr is captured to a
  # variable AND echoed to the user (so the relock output is visible and
  # available for the tail + skip-backstop scan).
  local relock_out relock_rc=0
  # pn's output is STREAMED live to stdout through tee (so the per-repo
  # `--== update <name> ==--` banners appear as pn goes, not only after it
  # exits) while tee also writes it to a scratch file for the tail + skip scan.
  # pipefail (injected by the builder) makes the pipeline fail on pn's rc, and
  # PIPESTATUS[0] -- expanded before the assignment -- carries pn's own rc.
  local relock_log
  relock_log=$(mktemp "${TMPDIR:-/tmp}/pnwf-relock.XXXXXX")
  env -u PN_WORKSPACE_ROOT PN_TRACE_HINT=1 pn workspace update --in-place --scope "$scope" 2>&1 | tee "$relock_log" || relock_rc=${PIPESTATUS[0]}
  relock_out=$(<"$relock_log")
  rm -f "$relock_log"

  # Relay pn's trace id BEFORE the rc check (its die would skip it): the last
  # line that is exactly `trace: <32 hex>`, never a mid-line mention.
  local trace_line
  trace_line=$(printf '%s\n' "$relock_out" | grep -E '^trace: [0-9a-f]{32}$' | tail -n 1 || true)
  if [[ -n $trace_line ]]; then
    printf 'update-relock: trace %s\n' "${trace_line#trace: }"
  fi

  # Relay each full-scope relock warning (pn prints it per repo, in place).
  # pn's line says "update-locks.sh commits kept" only for a repo whose script
  # ran; a repo without one gets no such clause, and neither does the relay.
  local warn_repo
  while IFS= read -r warn_repo; do
    [[ -n $warn_repo ]] || continue
    if [[ $warn_repo == kept:* ]]; then
      printf 'update-relock: warning: %s: flake relock failed (update-locks.sh commits kept)\n' "${warn_repo#kept:}"
    else
      printf 'update-relock: warning: %s: flake relock failed (flake inputs not moved)\n' "$warn_repo"
    fi
  done < <(printf '%s\n' "$relock_out" |
    sed -nE -e 's/.*⚠ ([^:]+): nix flake update \(all inputs\) failed after one retry — update-locks\.sh commits kept.*/kept:\1/p' \
      -e '/update-locks\.sh commits kept/!s/.*⚠ ([^:]+): nix flake update \(all inputs\) failed after one retry.*/\1/p')

  if [[ $relock_rc -ne 0 ]]; then
    die "update-relock: 'pn workspace update --in-place --scope $scope' failed (rc=$relock_rc) in set $root; inspect the set and re-run 'pnwf update-relock'. Last output:
$(printf '%s\n' "$relock_out" | tail -n 15)" "$relock_rc"
  fi

  # SKIP BACKSTOP (defense-in-depth): pn SKIPS a dirty / unprobeable member
  # (a non-fatal `continue` -- see update.go's updateInPlace) and STILL exits
  # 0, so a zero exit alone does NOT prove a COMPLETE relock. The pre-flight
  # above should already prevent this, but a landed+published incomplete
  # relock defeats the atomic-update purpose -- so scan the output for skip
  # markers and refuse success if any appear. Matches pn's two skip lines:
  # "⊘ skipping <name> — working tree has uncommitted changes" and
  # "⊘ skipping <name> — could not check working tree: …". The benign
  # "⊘ … — skipping update-locks.sh" banners do NOT match (they lack both
  # "⊘ skipping" and a dirty reason on the line).
  local skipped
  skipped=$(printf '%s\n' "$relock_out" |
    grep -E '⊘ skipping .*(uncommitted changes|could not check working tree)' || true)
  if [[ -n $skipped ]]; then
    die "update-relock: 'pn workspace update --in-place --scope $scope' skipped one or more repos, so the relock is INCOMPLETE -- refusing to report success:
$skipped"
  fi
}

# --- Top-level arg parsing + dispatch --------------------------------------

while [[ $# -gt 0 ]]; do
  case "$1" in
  -h | --help)
    show_help
    exit 0
    ;;
  --)
    shift
    break
    ;;
  --*)
    die_usage "unknown option: $1"
    ;;
  *)
    break
    ;;
  esac
  shift
done

if [[ $# -eq 0 ]]; then
  show_help
  exit 2
fi

SUBCOMMAND="$1"
shift

# Dispatch table for all ten pnwf subcommands (design spec §4.5 plus the
# residue probe added by bd pg2-buw8l); all are now implemented. sync-fetch
# and update-relock are mutating WORK-recipe helpers, not read-only probes
# like the rest -- see cmd_sync_fetch / cmd_update_relock.
case "$SUBCOMMAND" in
resolve) cmd_resolve "$@" ;;
repos) cmd_repos "$@" ;;
stage) cmd_stage "$@" ;;
fork-preflight) cmd_fork_preflight "$@" ;;
land-plan) cmd_land_plan "$@" ;;
cleanup) cmd_cleanup "$@" ;;
status) cmd_status "$@" ;;
sync-fetch) cmd_sync_fetch "$@" ;;
publish-canonical) cmd_publish_canonical "$@" ;;
update-relock) cmd_update_relock "$@" ;;
residue) cmd_residue "$@" ;;
*)
  die_usage "unknown subcommand: $SUBCOMMAND"
  ;;
esac
