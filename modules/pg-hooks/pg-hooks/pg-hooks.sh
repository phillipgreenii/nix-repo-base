# shellcheck shell=bash

# pg-hooks: inspect and run the per-clone hook bundle (design: per-clone hook
# bundle, sections 5.1, 5.3, 5.4, 7.1). The builder prepends pg-hooks-lib.bash,
# which provides pgh_* (pointer, bundle, stamp, messages, exit codes).
#
# Messages start with "pg-hooks:" and go to stderr; stdout carries only the
# requested output of status, list and explain.
#
# BASH 3.2 COMPATIBLE (see pg-hooks-lib.bash): no mapfile, no associative
# arrays, and empty arrays expand as ${a[@]+"${a[@]}"}.

show_help() {
  cat <<'HELP'
pg-hooks: inspect and run the per-clone hook bundle

Usage: pg-hooks [command] [args]

Commands:
  status [--porcelain]   Report the bundle state (exit code carries the state);
                         --porcelain adds hooks= (runs|skipped|failing|n/a), the
                         key consumers branch on; see docs/hooks.md
  list                   List the stages that have configured hooks
  explain <stage>        Show what a stage runs and which hooks it holds
  run <stage> [--timings] [files...|--all-files] [-- prek-args]
                         Run a stage's hooks now (staged files by default);
                         --timings also prints each passing hook and its duration
  run pre-land [--timings] [--base <rev>] [<ref>]
                         Run the pre-commit hooks over the branch diff (--base
                         starts the range at <rev> instead of the primary branch)
  run <stage> --only fix|check
                         Run only the hooks classified fix (they may rewrite files:
                         formatters, generators) or only those classified check (they
                         MUST NOT change the tree; exit 10 if one does). Every hook is
                         classified in the bundle's hook-kinds.json; an unclassified
                         hook exits 12. The default fixers are treefmt,
                         trailing-whitespace and end-of-file-fixer.
  fix                    Apply the repo's fixers to the staged files and restage them
                         (also installed as: pre-commit-fix)

Common tasks:
  before committing:  git add <files>; pg-hooks fix; git commit
  before landing:     pg-hooks run pre-land
  diagnose:           pg-hooks status

Options:
  -h, --help     Show this help message
  -v, --version  Show version information

Exit codes:
  0   success or nothing to do
  2   usage error, unknown stage, refused operation, or not in a git repo
  10  a hook or fixer failed
  11  file(s) skipped (staged and unstaged changes)
  12  bundle broken (pointer invalid or bin/prek not runnable)
  13  no bundle (run, fix, list, explain) in a clone that has a flake.nix
      (a clone with no flake.nix, or with pg-hooks.enabled=false, is
      not-enrolled: exit 0 and one "pg-hooks: NOT run: ..." line on stderr)
  14  status only: bundle stale
  15  status only: hooks unreachable (core.hooksPath bypasses <common-dir>/hooks)
  16  status only: clone relocated
  75  run pre-land only: transient stop (a test timeout or no free runner
      slot); retry later

Environment:
  PG_HOOKS_PROGRESS_AFTER_S  print one progress line after N seconds (default 3; 0 disables)
  PG_HOOKS_TIMINGS           1 makes every run behave as run --timings
  XDG_STATE_HOME            fix appends timings to $XDG_STATE_HOME/pg-hooks/timings.jsonl
                             (default ~/.local/state)
HELP
}

# The stage names prek understands, plus pre-land (a pg-hooks pseudo-stage).
PGH_KNOWN_STAGES="pre-commit pre-merge-commit pre-push pre-rebase commit-msg prepare-commit-msg post-checkout post-commit post-merge post-rewrite manual pre-land"

die() {
  printf 'pg-hooks: %s\n' "$1" >&2
  exit "${2:-$PGH_USAGE}"
}

is_known_stage() {
  local s
  for s in $PGH_KNOWN_STAGES; do
    if [[ $s == "$1" ]]; then
      return 0
    fi
  done
  return 1
}

# need_repo [--work-tree]: load the git context (top level of this shell, never
# in a command substitution) or exit 2.
need_repo() {
  pgh_ctx --toplevel || die "not inside a git repository"
  if [[ ${1:-} == --work-tree && -z $PGH_TOP ]]; then
    die "this command needs a work tree (this is a bare repository)"
  fi
  return 0
}

# physical_dir <path>: the physical path when the directory exists, else the
# path unchanged.
physical_dir() {
  if [[ -d $1 ]]; then
    (cd -P "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
  else
    printf '%s\n' "$1"
  fi
}

# bundle_repo <bundle>: the repo name recorded in the bundle, else the
# canonical clone's directory name.
bundle_repo() {
  local repo=""
  if [[ -n $1 && -f $1/meta.json ]]; then
    repo=$(jq -r '.repo // ""' "$1/meta.json" 2>/dev/null) || repo=""
  fi
  if [[ -z $repo ]]; then
    repo=$(pgh_repo_name) || repo="unknown"
  fi
  printf '%s\n' "$repo"
}

# --- bundle resolution -------------------------------------------------------
#
# resolve_bundle sets, at the caller's level:
#   RB_DIR     the selected pg-hooks dir (private if it has `current`, else shared)
#   RB_GEN     gen-N, or empty
#   RB_BUNDLE  <dir>/<gen>/bundle, or empty
#   RB_STATUS  0 usable, 12 broken, 13 none
#   RB_REASON  why it is broken (RB_STATUS 12)
resolve_bundle() {
  local rc=0
  RB_DIR=$(pgh_select_dir) || die "not inside a git repository"
  RB_GEN=""
  RB_BUNDLE=""
  RB_REASON=""
  RB_GEN=$(pgh_read_pointer "$RB_DIR") || rc=$?
  if ((rc != 0)); then
    RB_GEN=""
    RB_STATUS=$rc
    if ((rc == 12)); then
      RB_REASON="pointer $RB_DIR/current is invalid"
    fi
    return 0
  fi
  rc=0
  RB_BUNDLE=$(pgh_bundle "$RB_DIR" "$RB_GEN") || rc=$?
  RB_STATUS=$rc
  if ((rc == 12)); then
    RB_REASON="bin/prek or bin/pg-hooks-run is not executable"
  elif ((rc != 0)); then
    RB_BUNDLE=""
  fi
  return 0
}

# hooks_unreachable: status 0 (and UR_VALUE/UR_ORIGIN set) when git does NOT run
# hooks from <common-dir>/hooks. A core.hooksPath that resolves there is fine; a
# global/system one is fine only when it names the dispatcher (a directory
# holding an executable pre-commit, which chains to <common-dir>/hooks).
hooks_unreachable() {
  local line scope origin value resolved want
  line=$(git config --show-scope --show-origin --get core.hooksPath 2>/dev/null) || return 1
  [[ -n $line ]] || return 1
  scope=${line%%$'\t'*}
  line=${line#*$'\t'}
  origin=${line%%$'\t'*}
  value=${line#*$'\t'}
  [[ -n $value ]] || return 1
  UR_VALUE=$value
  UR_ORIGIN=${origin#file:}
  # git reports a repository config file relative (".git/config"); name it by
  # its absolute path so the operator-facing message is unambiguous.
  case $UR_ORIGIN in
  /*) ;;
  *)
    case $scope in
    local) UR_ORIGIN=$PGH_COMMON/config ;;
    worktree) UR_ORIGIN=$PGH_GITDIR/config.worktree ;;
    esac
    ;;
  esac
  case $value in
  /*) resolved=$value ;;
  \~/*) resolved=${HOME:-}/${value#\~/} ;;
  *) resolved=${PGH_TOP:-$PWD}/$value ;;
  esac
  want=$(physical_dir "$PGH_COMMON/hooks")
  if [[ $(physical_dir "$resolved") == "$want" ]]; then
    return 1
  fi
  case $scope in
  global | system)
    if [[ -x $resolved/pre-commit ]]; then
      return 1
    fi
    ;;
  esac
  return 0
}

# compute_stale <dir> <gen>: status 0 when the bundle is stale. Sets
# ST_DIFFERS (1 when the stamp differs) and ST_NOTES (override notes). Pure: no
# warning marker and no output (pgh_stale_check is the hook-time variant).
compute_stale() {
  local gdir=$1/$2 src meta recorded current p
  src=$gdir/source.json
  meta=$gdir/bundle/meta.json
  ST_DIFFERS=0
  ST_NOTES=""
  [[ -f $src && -n $PGH_TOP ]] || return 1
  recorded=$(jq -r '.stamp // ""' "$src" 2>/dev/null) || recorded=""
  local inputs=()
  while IFS= read -r p; do
    if [[ -n $p ]]; then
      inputs+=("$p")
    fi
  done < <(pgh_stamp_inputs "$meta")
  current=$(
    cd "$PGH_TOP" 2>/dev/null || exit 0
    pgh_stamp "${inputs[@]}"
  ) || current=""
  if [[ -n $current && $current != unknown && $current != "$recorded" ]]; then
    ST_DIFFERS=1
  fi
  ST_NOTES=$(_pgh_overrides_changed "$src")
  if [[ $ST_DIFFERS == 1 || -n $ST_NOTES ]]; then
    return 0
  fi
  return 1
}

# bundle_stages <bundle>: comma list of the bundle's stages.
bundle_stages() {
  local b=$1 out=""
  if [[ -f $b/stages.json ]]; then
    out=$(jq -r 'keys_unsorted | join(",")' "$b/stages.json" 2>/dev/null) || out=""
  elif [[ -f $b/meta.json ]]; then
    out=$(jq -r '(.stages // []) | join(",")' "$b/meta.json" 2>/dev/null) || out=""
  fi
  printf '%s\n' "$out"
}

# --- status ------------------------------------------------------------------

cmd_status() {
  local porcelain=0
  while [[ $# -gt 0 ]]; do
    case $1 in
    --porcelain) porcelain=1 ;;
    -h | --help)
      show_help
      return 0
      ;;
    *) die "status: unknown argument: $1" ;;
    esac
    shift
  done
  need_repo
  resolve_bundle

  local state="" code=0 clone_path="" reinstall repo stages="" hooks=""
  local relocated=0 unreachable=0 not_enrolled=""
  UR_VALUE=""
  UR_ORIGIN=""
  pgh_flag_state
  if [[ $PGH_FLAG == false ]]; then
    not_enrolled=opted-out
  elif hooks_unreachable; then
    unreachable=1
  fi
  if [[ -n $RB_GEN && -f $RB_DIR/$RB_GEN/source.json ]] && ((RB_STATUS == 0 || RB_STATUS == 12)); then
    clone_path=$(jq -r '.clone_path // ""' "$RB_DIR/$RB_GEN/source.json" 2>/dev/null) || clone_path=""
    if [[ -n $clone_path && $(physical_dir "$clone_path") != "$(physical_dir "$PGH_COMMON")" ]]; then
      relocated=1
    fi
  fi

  # Precedence: an explicit opt-out (not-enrolled) > relocated > unreachable >
  # broken > stale > present; with no bundle: unreachable, else not-enrolled
  # when there is no flake, else missing.
  # hooks= (what the git hook stub does): runs, skipped, failing or n/a.
  if [[ -n $not_enrolled ]]; then
    state=not-enrolled
    code=$PGH_OK
    hooks=n/a
  elif ((relocated)); then
    state=relocated
    code=$PGH_RELOCATED
    hooks=runs
  elif ((unreachable)); then
    state=unreachable
    code=$PGH_UNREACHABLE
    hooks=skipped
  elif ((RB_STATUS == 12)); then
    state=broken
    code=$PGH_BROKEN
    # An invalid pointer leaves the stub with no bundle (skipped); a bundle
    # whose bin/prek is not executable is run by the stub and exits 12 (failing).
    if [[ $RB_REASON == pointer* ]]; then
      hooks=skipped
    else
      hooks=failing
    fi
  elif ((RB_STATUS == 0)); then
    hooks=runs
    if compute_stale "$RB_DIR" "$RB_GEN"; then
      state=stale
      code=$PGH_STALE
    else
      state=present
      code=$PGH_OK
    fi
  elif no_flake; then
    state=not-enrolled
    code=$PGH_OK
    hooks=n/a
    not_enrolled=no-flake
  else
    state=missing
    code=$PGH_NO_BUNDLE
    hooks=skipped
  fi

  local bundle_path="" generation=""
  if [[ -n $RB_BUNDLE && -z $not_enrolled ]]; then
    bundle_path=$RB_BUNDLE
    generation=$RB_GEN
    stages=$(bundle_stages "$RB_BUNDLE")
  fi
  # A linked worktree without a private bundle reinstalls through its private
  # command; everything else through the selected dir's `reinstall` file.
  if [[ -n $not_enrolled ]]; then
    reinstall=""
  elif [[ $state == missing ]] && pgh_is_linked; then
    reinstall=$(pgh_reinstall "$(pgh_private_dir)")
  else
    reinstall=$(pgh_reinstall "$RB_DIR")
  fi

  if ((porcelain)); then
    printf 'state=%s\nbundle=%s\ngeneration=%s\nstages=%s\nreinstall=%s\nhooks=%s\n' \
      "$state" "$bundle_path" "$generation" "$stages" "$reinstall" "$hooks"
  else
    printf 'state:      %s\nbundle:     %s\ngeneration: %s\nstages:     %s\nreinstall:  %s\nhooks:      %s\n' \
      "$state" "$bundle_path" "$generation" "$stages" "$reinstall" "$hooks"
    if [[ $PGH_FLAG == invalid ]]; then
      printf 'pg-hooks: warning: pg-hooks.enabled is not a valid boolean; treating it as unset\n' >&2
    fi
    repo=$(bundle_repo "$bundle_path")
    case $state in
    not-enrolled) pgh_msg_not_enrolled "$not_enrolled" ;;
    relocated) pgh_msg_relocated "$clone_path" "$reinstall" ;;
    unreachable) pgh_msg_unreachable "$PGH_COMMON" "$UR_VALUE" "$UR_ORIGIN" "$(pgh_canonical)" ;;
    broken) pgh_msg_broken "$repo" "$RB_REASON" "$RB_DIR" ;;
    stale)
      local built_at
      built_at=$(jq -r '.built_at // "unknown"' "$RB_DIR/$RB_GEN/source.json" 2>/dev/null) || built_at=unknown
      if [[ $ST_DIFFERS == 1 && $RB_DIR == "$(pgh_shared_dir)" ]] && pgh_is_linked; then
        pgh_msg_worktree_differs "$(pgh_private_reinstall)"
      else
        pgh_msg_stale "$repo" "$built_at" "$reinstall" "$ST_NOTES"
      fi
      ;;
    missing) printf 'pg-hooks: no hook bundle for %s. Fix: %s\n' "$repo" "$reinstall" >&2 ;;
    esac
  fi
  return "$code"
}

# --- shared by list, explain and run ----------------------------------------

# require_bundle <what>: resolve the bundle; return 0 when usable. A broken
# bundle exits 12; no bundle returns 13.
require_bundle() {
  local repo
  resolve_bundle
  if ((RB_STATUS == 12)); then
    repo=$(bundle_repo "$RB_BUNDLE")
    pgh_msg_broken "$repo" "$RB_REASON" "$RB_DIR"
    exit "$PGH_BROKEN"
  fi
  return "$RB_STATUS"
}

# no_flake: status 0 when this clone has no flake pg-hooks could install from
# (no flake.nix at the canonical flake dir) or is a bare repository. Needs a
# loaded git context (need_repo).
no_flake() {
  local c
  if [[ -z ${PGH_TOP:-} ]]; then
    return 0
  fi
  c=$(pgh_canonical) || return 0
  [[ ! -f $(pgh_flake_dir "$c")/flake.nix ]]
}

# opted_out_exit: exit 0 with the NOT-run line when pg-hooks.enabled is false.
# An explicit opt-out outranks any bundle.
opted_out_exit() {
  pgh_flag_state
  if [[ $PGH_FLAG == false ]]; then
    pgh_msg_not_enrolled opted-out
    exit 0
  fi
  return 0
}

# no_bundle_exit <stage-or-command>: the explicit-invocation exit for no bundle
# (D3): exit 0 with the NOT-run line when the clone has no flake (not
# enrolled), else the notice and exit 13.
no_bundle_exit() {
  if no_flake; then
    pgh_msg_not_enrolled no-flake
    exit 0
  fi
  pgh_msg_no_bundle "$(pgh_repo_name)" "$1"
  exit "$PGH_NO_BUNDLE"
}

# --- list and explain --------------------------------------------------------

cmd_list() {
  if [[ $# -gt 0 ]]; then
    case $1 in
    -h | --help)
      show_help
      return 0
      ;;
    *) die "list: unexpected argument: $1" ;;
    esac
  fi
  need_repo
  opted_out_exit
  if ! require_bundle; then
    no_bundle_exit list
  fi
  if [[ -f $RB_BUNDLE/stages.json ]]; then
    jq -r 'keys_unsorted[]' "$RB_BUNDLE/stages.json"
    if jq -e 'has("pre-commit")' "$RB_BUNDLE/stages.json" >/dev/null 2>&1; then
      printf 'pre-land\n'
    fi
  fi
  return 0
}

# stage_trigger <stage>: what fires it, for explain.
stage_trigger() {
  case $1 in
  pre-commit) printf 'git commit\n' ;;
  pre-merge-commit) printf 'git merge (before the merge commit)\n' ;;
  pre-push) printf 'git push\n' ;;
  pre-rebase) printf 'git rebase\n' ;;
  commit-msg) printf 'git commit (message check)\n' ;;
  prepare-commit-msg) printf 'git commit (message preparation)\n' ;;
  post-checkout) printf 'git checkout / switch / worktree add\n' ;;
  post-commit) printf 'git commit (after it is made)\n' ;;
  post-merge) printf 'git merge / pull\n' ;;
  post-rewrite) printf 'git commit --amend / rebase (after rewriting)\n' ;;
  manual) printf 'nothing automatic; only pg-hooks run manual\n' ;;
  pre-land) printf 'ff-merge-to-main FF-1b, before a land\n' ;;
  esac
}

cmd_explain() {
  local stage=${1:-}
  case $stage in
  -h | --help)
    show_help
    return 0
    ;;
  "") die "explain: a stage is required (try: pg-hooks list)" ;;
  esac
  if [[ $# -gt 1 ]]; then
    die "explain: unexpected argument: $2"
  fi
  is_known_stage "$stage" || die "explain: unknown stage: $stage"
  need_repo
  opted_out_exit
  if ! require_bundle; then
    no_bundle_exit explain
  fi
  local source_stage=$stage n
  if [[ $stage == pre-land ]]; then
    source_stage=pre-commit
  fi
  n=0
  if [[ -f $RB_BUNDLE/stages.json ]]; then
    n=$(jq -r --arg s "$source_stage" '(.[$s] // []) | length' "$RB_BUNDLE/stages.json" 2>/dev/null) || n=0
  fi
  printf 'stage: %s\n' "$stage"
  printf 'triggered by: %s\n' "$(stage_trigger "$stage")"
  if [[ $stage == pre-land ]]; then
    printf 'runs: the pre-commit hooks over the branch diff (pg-hooks run pre-land [--base <rev>] [<ref>])\n'
  else
    printf 'runs: pg-hooks run %s [files...|--all-files] [-- prek-args]\n' "$stage"
  fi
  if ((n == 0)); then
    printf 'hooks: none configured\n'
    return 0
  fi
  printf 'hooks (%s):\n' "$n"
  jq -r --arg s "$source_stage" '
    (.[$s] // [])[]
    | if type == "string" then "  " + .
      else "  " + .id + ": " + (.reason // .description // .id) end
  ' "$RB_BUNDLE/stages.json"
  return 0
}

# --- run ---------------------------------------------------------------------

# primary_branch: pgii-integrate-branch.primaryBranch, else origin/HEAD's branch
# name, else main.
primary_branch() {
  local p=""
  p=$(git config --get pgii-integrate-branch.primaryBranch 2>/dev/null) || p=""
  if [[ -z $p ]]; then
    p=$(git symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) || p=""
    p=${p#refs/remotes/origin/}
  fi
  if [[ -z $p ]]; then
    p=main
  fi
  printf '%s\n' "$p"
}

cmd_run() {
  local stage=${1:-}
  case $stage in
  -h | --help)
    show_help
    return 0
    ;;
  "") die "run: a stage is required (try: pg-hooks list)" ;;
  esac
  shift
  is_known_stage "$stage" || die "run: unknown stage: $stage"

  local all_files=0 ref="" arg timings=0 base="" have_base=0 only=""
  if [[ ${PG_HOOKS_TIMINGS:-} == 1 ]]; then
    timings=1
  fi
  local -a files=()
  local -a raw=()
  while [[ $# -gt 0 ]]; do
    arg=$1
    case $arg in
    --)
      shift
      if [[ $# -gt 0 ]]; then
        raw=("$@")
      fi
      break
      ;;
    --all-files) all_files=1 ;;
    --timings) timings=1 ;;
    --only)
      if [[ $# -lt 2 ]]; then
        die "run: --only needs fix or check"
      fi
      case $2 in
      fix | check) only=$2 ;;
      *) die "run: --only takes fix or check, not: $2" ;;
      esac
      shift
      ;;
    --base)
      if [[ $stage != pre-land ]]; then
        die "run: --base is only for pre-land"
      fi
      if [[ $# -lt 2 || -z $2 || $2 == -* ]]; then
        die "run pre-land: --base needs a <rev>"
      fi
      base=$2
      have_base=1
      shift
      ;;
    -*) die "run: unknown option: $arg (put raw prek flags after --)" ;;
    *)
      if [[ $stage == pre-land ]]; then
        if [[ -n $ref ]]; then
          die "run pre-land takes at most one <ref>"
        fi
        ref=$arg
      else
        files+=("$arg")
      fi
      ;;
    esac
    shift
  done
  if [[ $stage == pre-land && $all_files == 1 ]]; then
    die "run pre-land does not take --all-files"
  fi
  if ((all_files)) && ((${#files[@]} > 0)); then
    die "run: give file paths or --all-files, not both"
  fi

  need_repo --work-tree
  opted_out_exit

  local cfg prek repo
  if require_bundle; then
    cfg=$RB_BUNDLE/prek-config.json
    prek=$RB_BUNDLE/bin/prek
    repo=$(bundle_repo "$RB_BUNDLE")
  else
    no_bundle_exit "$stage"
  fi

  # pre-land is the gate that blocks a land, so a stale PRIVATE bundle (a linked
  # worktree's own bundle) is named on EVERY run, not once per stamp: the hooks
  # still run, and a later failure must not hide the cause. No refusal, no rebuild.
  if [[ $stage == pre-land ]] && pgh_is_linked && [[ $RB_DIR == "$(pgh_private_dir)" ]] &&
    compute_stale "$RB_DIR" "$RB_GEN"; then
    local built_at
    built_at=$(jq -r '.built_at // "unknown"' "$RB_DIR/$RB_GEN/source.json" 2>/dev/null) || built_at=unknown
    pgh_msg_stale "$repo" "$built_at" "$(pgh_reinstall "$RB_DIR")" "$ST_NOTES"
  fi

  local orig
  orig=$(pwd -P)

  local prek_stage=$stage
  local -a args
  # -q keeps a passing run silent. --timings swaps it for prek's -v, which
  # prints every hook's "Passed" line with a "- duration:" line (verified on
  # the pinned prek 0.3.11; -q hides both).
  if ((timings)); then
    args=(-v run -c "$cfg")
  else
    args=(-q run -c "$cfg")
  fi
  if [[ $stage == pre-land ]]; then
    prek_stage=pre-commit
    ref=${ref:-HEAD}
    local head want primary
    head=$(git rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) || die "run pre-land: this branch has no commits"
    want=$(git rev-parse --verify -q "$ref^{commit}" 2>/dev/null) || die "run pre-land: cannot resolve ref: $ref"
    if [[ $head != "$want" ]]; then
      die "run pre-land refuses $ref: it is not the commit checked out in this worktree (HEAD is $head); prek reads working-tree files, so check $ref out first"
    fi
    if ((have_base)); then
      primary=$base
      git rev-parse --verify -q "$primary^{commit}" >/dev/null 2>&1 || die "run pre-land: cannot resolve --base: $primary"
    else
      primary=$(primary_branch)
      git rev-parse --verify -q "$primary^{commit}" >/dev/null 2>&1 || die "run pre-land: cannot resolve the primary branch: $primary"
    fi
    args+=(--hook-stage "$prek_stage" --from-ref "$primary" --to-ref "$ref")
  else
    args+=(--hook-stage "$prek_stage")
  fi
  if ((all_files)); then
    args+=(--all-files)
  fi
  local -a only_ids=()
  if [[ -n $only ]]; then
    local kinds_file=$RB_BUNDLE/hook-kinds.json unclassified id
    if [[ ! -f $kinds_file ]] || ! jq -e 'type == "object"' "$kinds_file" >/dev/null 2>&1; then
      pgh_msg_broken "$repo" "hook-kinds.json is missing or invalid (--only needs every hook classified fix or check)" "$RB_DIR"
      return "$PGH_BROKEN"
    fi
    unclassified=$(jq -r --arg s "$prek_stage" --slurpfile k "$kinds_file" '
      (.[$s] // [])[] | (if type == "string" then . else .id end)
      | select(($k[0][.] // "") as $v | $v != "fix" and $v != "check")
    ' "$RB_BUNDLE/stages.json" 2>/dev/null) || unclassified=""
    if [[ -n $unclassified ]]; then
      pgh_msg_broken "$repo" "hook(s) not classified fix or check in hook-kinds.json: ${unclassified//$'\n'/ }" "$RB_DIR"
      return "$PGH_BROKEN"
    fi
    while IFS= read -r id; do
      only_ids+=("$id")
    done < <(jq -r --arg s "$prek_stage" --arg o "$only" --slurpfile k "$kinds_file" '
      (.[$s] // [])[] | (if type == "string" then . else .id end)
      | select($k[0][.] == $o)
    ' "$RB_BUNDLE/stages.json")
    if ((${#only_ids[@]} == 0)); then
      return 0
    fi
    # Hook ids are positional; keep them ahead of --files, which takes many values.
    args=("${args[@]:0:4}" "${only_ids[@]}" "${args[@]:4}")
  fi
  if ((${#raw[@]} > 0)); then
    args+=("${raw[@]}")
  fi
  if ((${#files[@]} > 0)); then
    local f abs
    args+=(--files)
    for f in "${files[@]}"; do
      case $f in
      /*) abs=$f ;;
      *) abs=$orig/$f ;;
      esac
      case $abs in
      "$PGH_TOP"/*) abs=${abs#"$PGH_TOP"/} ;;
      esac
      args+=("$abs")
    done
  fi

  cd "$PGH_TOP" || die "cannot enter $PGH_TOP"

  local progress_after=${PG_HOOKS_PROGRESS_AFTER_S:-3}
  if [[ $progress_after =~ ^[0-9]+$ ]] && ((progress_after > 0)); then
    pgh_progress_start "$progress_after" "pg-hooks: running $stage hooks in $repo..."
    trap pgh_progress_stop EXIT
  fi
  local rc=0 transient=""
  if [[ $stage == pre-land ]]; then
    # Ask the test runner to report transient stops (test timeout, no free slot)
    # here, so they exit 75 instead of 10. Other stages leave it unset.
    transient=$(mktemp "${TMPDIR:-/tmp}/pg-hooks-transient.XXXXXX") || transient=""
    if [[ -n $transient ]]; then
      export PG_TEST_RUNNER_TRANSIENT_FILE=$transient
    fi
  fi
  local before="" after=""
  if [[ $only == check ]]; then
    before=$(tree_fingerprint)
  fi
  "$prek" "${args[@]}" || rc=$?
  pgh_progress_stop
  if [[ $only == check ]]; then
    after=$(tree_fingerprint)
  fi
  if [[ -n $transient ]]; then
    local reason="" extra=0
    if ((rc != 0)) && [[ -s $transient ]]; then
      reason=$(head -n 1 "$transient")
      extra=$(($(wc -l <"$transient") - 1))
    fi
    rm -f "$transient"
    if [[ -n $reason ]]; then
      pgh_report_transient "$stage" "$reason" "$extra"
      return 75
    fi
  fi
  if ((rc != 0)); then
    pgh_msg_hooks_failed "$stage" "$repo"
    return "$PGH_FAILED"
  fi
  if [[ $only == check && $before != "$after" ]]; then
    printf 'pg-hooks: --only check changed the working tree: a hook classified check rewrote files; classify it fix (hookKinds) or fix the hook.\n' >&2
    return "$PGH_FAILED"
  fi
  return 0
}

# tree_fingerprint: a hash of the working tree's state (status, diff against
# HEAD, untracked file contents), for the --only check read-only guard.
tree_fingerprint() {
  {
    git status --porcelain=v1 -z --untracked-files=all
    git diff --no-ext-diff HEAD
    git ls-files -z --others --exclude-standard | xargs -0 cat
  } 2>/dev/null | git hash-object --stdin
}

# Prints the stderr message for a transient stop. $2 is line 1 of the transient
# file: TAB separated token and details (see pg-test-runner); $3 counts further
# lines. States only what is known: a timeout or no free slot, never a cause.
pgh_report_transient() {
  local stage=$1 line=$2 more=$3 token path a b msg
  IFS=$'\t' read -r token path a b <<<"$line"
  case $token in
  runner-cap)
    msg="project $path exceeded its ${a}s test cap ($b); retry, or raise the cap"
    ;;
  runner-no-slot)
    msg="all runner slots were busy for ${a}s (maxConcurrentRuns=$b), so project $path was not run; retry later"
    ;;
  *)
    msg="transient stop ($line); retry later"
    ;;
  esac
  if ((more > 0)); then
    msg="$msg (and $more more stopped project(s); see the runner output above)"
  fi
  printf 'pg-hooks: %s hooks stopped: %s\n' "$stage" "$msg" >&2
}

# --- fix ---------------------------------------------------------------------
#
# pg-hooks fix (spec 5.2): run the bundle's fixers over the STAGED files of this
# checkout, in the order of the bundle's fixers.json, and restage only the files
# a fixer changed. Never `prek run`: prek's hooks are check-mode.

FIX_BATCH=200
FIX_CONVERGE_MAX=5

# fix_refuse_in_progress: exit 2 while a merge, rebase, cherry-pick, revert or
# `git am` is in progress in this checkout (its git dir is per worktree).
fix_refuse_in_progress() {
  local g=$PGH_GITDIR what=""
  if [[ -e $g/MERGE_HEAD ]]; then
    what=merge
  elif [[ -d $g/rebase-merge || -d $g/rebase-apply ]]; then
    what=rebase
  elif [[ -e $g/CHERRY_PICK_HEAD ]]; then
    what=cherry-pick
  elif [[ -e $g/REVERT_HEAD ]]; then
    what=revert
  fi
  if [[ -n $what ]]; then
    die "fix refused: a $what is in progress in this checkout; finish or abort it first (fixers restage files, which would corrupt it)"
  fi
  return 0
}

# fix_glob_match <path> <glob>...: status 0 when <path> matches any glob. A glob
# is a shell pattern, so `*` also crosses `/` (`*.nix` matches a/b/c.nix).
fix_glob_match() {
  local f=$1 g
  shift
  for g in "$@"; do
    # shellcheck disable=SC2254  # the glob is meant to be a pattern, not a literal
    case $f in $g) return 0 ;; esac
  done
  return 1
}

# fix_hash_files <file>...: fill FIX_HASHES (parallel to the arguments) with the
# content hash of each file; "-" for a file that cannot be read.
fix_hash_files() {
  local -a all=("$@") batch
  local i=0 n=$# out h f
  FIX_HASHES=()
  while ((i < n)); do
    batch=("${all[@]:i:FIX_BATCH}")
    if out=$(git hash-object -- "${batch[@]}" 2>/dev/null); then
      while IFS= read -r h; do
        FIX_HASHES+=("$h")
      done <<<"$out"
    else
      for f in "${batch[@]}"; do
        if h=$(git hash-object -- "$f" 2>/dev/null); then
          FIX_HASHES+=("$h")
        else
          FIX_HASHES+=("-")
        fi
      done
    fi
    i=$((i + FIX_BATCH))
  done
  return 0
}

# fix_record_timing <tool> <files> <seconds> <exit>: append one JSON line to
# ${XDG_STATE_HOME:-$HOME/.local/state}/pg-hooks/timings.jsonl. An unwritable
# state dir MUST NOT fail the run.
fix_record_timing() {
  local dir=${XDG_STATE_HOME:-${HOME:+$HOME/.local/state}}
  [[ -n $dir ]] || return 0
  dir=$dir/pg-hooks
  {
    mkdir -p "$dir" &&
      jq -nc --arg tool "$1" --argjson files "$2" --argjson seconds "$3" --argjson exit "$4" \
        '{tool: $tool, files: $files, seconds: $seconds, exit: $exit}' >>"$dir/timings.jsonl"
  } 2>/dev/null || true
  return 0
}

# fix_invoke: run FX_ARGV over the batch FX_BATCH once; sets FIX_RC and leaves
# the tool's combined output in $FIX_TMP/out. Two behaviors beyond a plain call:
#  - a nonzero exit is retried once on the same files. Several fixers (the
#    pre-commit-hooks trailing-whitespace and end-of-file fixers) exit 1 AFTER
#    fixing a file; the retry sees the fixed file and exits 0, while a real
#    failure fails again.
#  - treefmt runs to convergence: repeated until the files stop changing, at
#    most FIX_CONVERGE_MAX passes (prettier markdown can need 2+).
fix_invoke() {
  local out=$FIX_TMP/out pass=0 converge=0 before="" after=""
  FIX_RC=0
  if [[ $FX_MODE == files && ${FX_ARGV[0]##*/} == treefmt ]]; then
    converge=1
  fi
  while :; do
    pass=$((pass + 1))
    if ((converge)); then
      fix_hash_files "${FX_BATCH[@]}"
      before="${FIX_HASHES[*]}"
    fi
    FIX_RC=0
    "${FX_ARGV[@]}" "${FX_BATCH[@]}" >"$out" 2>&1 </dev/null || FIX_RC=$?
    if ((FIX_RC != 0)); then
      FIX_RC=0
      "${FX_ARGV[@]}" "${FX_BATCH[@]}" >"$out" 2>&1 </dev/null || FIX_RC=$?
      if ((FIX_RC != 0)); then
        return 0
      fi
    fi
    if ((! converge)); then
      return 0
    fi
    fix_hash_files "${FX_BATCH[@]}"
    after="${FIX_HASHES[*]}"
    if [[ $before == "$after" ]]; then
      return 0
    fi
    if ((pass >= FIX_CONVERGE_MAX)); then
      printf 'pg-hooks: fixer %s did not converge in %s passes; the files may change again on the next run.\n' \
        "$FX_NAME" "$FIX_CONVERGE_MAX" >&2
      return 0
    fi
  done
}

# fix_run_fixer: run the fixer described by FX_NAME / FX_MODE / FX_ARGV over
# FX_FILES, in batches of at most FIX_BATCH paths (one path per call in
# per-file mode). Exits 10 on a failure.
fix_run_fixer() {
  local started=$SECONDS total=${#FX_FILES[@]} i=0 step=$FIX_BATCH elapsed
  if [[ $FX_MODE == per-file ]]; then
    step=1
  fi
  while ((i < total)); do
    FX_BATCH=("${FX_FILES[@]:i:step}")
    fix_invoke
    if ((FIX_RC != 0)); then
      elapsed=$((SECONDS - started))
      fix_record_timing "$FX_NAME" "$total" "$elapsed" "$FIX_RC"
      pgh_progress_stop
      printf 'pg-hooks: fixer %s failed on %s (exit %s); its output follows:\n' \
        "$FX_NAME" "${FX_BATCH[*]}" "$FIX_RC" >&2
      cat "$FIX_TMP/out" >&2
      printf 'Fix by hand, git add the file(s), then rerun pg-hooks fix.\n' >&2
      exit "$PGH_FAILED"
    fi
    i=$((i + step))
  done
  elapsed=$((SECONDS - started))
  fix_record_timing "$FX_NAME" "$total" "$elapsed" 0
  return 0
}

cmd_fix() {
  case ${1:-} in
  "") ;;
  -h | --help)
    show_help
    return 0
    ;;
  *) die "fix: unexpected argument: $1 (fix takes no arguments; it works on the staged files)" ;;
  esac

  need_repo --work-tree
  opted_out_exit
  fix_refuse_in_progress
  if ! require_bundle; then
    no_bundle_exit fix
  fi
  local repo fixers_file=$RB_BUNDLE/fixers.json
  repo=$(bundle_repo "$RB_BUNDLE")
  if [[ ! -f $fixers_file ]] || ! jq -e 'type == "array"' "$fixers_file" >/dev/null 2>&1; then
    pgh_msg_broken "$repo" "fixers.json is missing or invalid" "$RB_DIR"
    return "$PGH_BROKEN"
  fi

  cd "$PGH_TOP" || die "cannot enter $PGH_TOP"

  # The staged files that still exist (added, copied, modified, renamed).
  local f
  local -a staged=() unstaged=() cand=() skipped=()
  while IFS= read -r -d '' f; do
    staged+=("$f")
  done < <(git diff --cached --name-only -z --no-ext-diff --diff-filter=ACMR)
  if ((${#staged[@]} == 0)); then
    return 0
  fi

  # Repo excludes are prek regexes (the top-level `exclude` of the prek config),
  # applied with grep -E.
  local exclude="" rc=0
  FIX_TMP=$(mktemp -d)
  trap 'pgh_progress_stop; rm -rf "$FIX_TMP"' EXIT
  if [[ -f $RB_BUNDLE/prek-config.json ]]; then
    exclude=$(jq -r '.exclude // ""' "$RB_BUNDLE/prek-config.json" 2>/dev/null) || exclude=""
  fi
  local -a kept=()
  if [[ -n $exclude ]]; then
    printf '%s\0' "${staged[@]}" | grep -zEv -- "$exclude" >"$FIX_TMP/kept" || rc=$?
    if ((rc > 1)); then
      die "cannot apply the repo excludes: $exclude is not a valid extended regex" 1
    fi
    while IFS= read -r -d '' f; do
      kept+=("$f")
    done <"$FIX_TMP/kept"
  else
    kept=("${staged[@]}")
  fi

  # A kept file with both staged and unstaged changes is skipped untouched.
  while IFS= read -r -d '' f; do
    unstaged+=("$f")
  done < <(git diff --name-only -z --no-ext-diff)
  local k u hit
  for k in ${kept[@]+"${kept[@]}"}; do
    hit=0
    for u in ${unstaged[@]+"${unstaged[@]}"}; do
      if [[ $u == "$k" ]]; then
        hit=1
        break
      fi
    done
    if ((hit)); then
      skipped+=("$k")
    else
      cand+=("$k")
    fi
  done

  local -a before_hashes=() after_hashes=() changed=()
  if ((${#cand[@]} > 0)); then
    fix_hash_files "${cand[@]}"
    before_hashes=("${FIX_HASHES[@]}")

    local progress_after=${PG_HOOKS_PROGRESS_AFTER_S:-3}
    if [[ $progress_after =~ ^[0-9]+$ ]] && ((progress_after > 0)); then
      pgh_progress_start "$progress_after" "pg-hooks: running fixers in $repo..."
    fi

    local n i j count line
    local -a inc exc
    n=$(jq 'length' "$fixers_file")
    for ((i = 0; i < n; i++)); do
      FX_NAME=$(jq -r --argjson i "$i" '.[$i].name' "$fixers_file")
      FX_MODE=$(jq -r --argjson i "$i" '.[$i].mode // "files"' "$fixers_file")
      FX_ARGV=()
      # `command` is an argv array, or a string split on whitespace (store paths
      # contain no spaces).
      while IFS= read -r line; do
        FX_ARGV+=("$line")
      done < <(jq -r --argjson i "$i" \
        '.[$i].command | if type == "array" then . else (split(" ") | map(select(length > 0))) end | .[]' \
        "$fixers_file")
      if ((${#FX_ARGV[@]} == 0)); then
        pgh_progress_stop
        pgh_msg_broken "$repo" "fixer $FX_NAME has no command" "$RB_DIR"
        return "$PGH_BROKEN"
      fi
      inc=()
      while IFS= read -r line; do
        inc+=("$line")
      done < <(jq -r --argjson i "$i" '.[$i].includes // [] | .[]' "$fixers_file")
      exc=()
      while IFS= read -r line; do
        exc+=("$line")
      done < <(jq -r --argjson i "$i" '.[$i].excludes // [] | .[]' "$fixers_file")

      FX_FILES=()
      for f in "${cand[@]}"; do
        if ((${#inc[@]} > 0)) && ! fix_glob_match "$f" "${inc[@]}"; then
          continue
        fi
        if ((${#exc[@]} > 0)) && fix_glob_match "$f" "${exc[@]}"; then
          continue
        fi
        FX_FILES+=("$f")
      done
      if ((${#FX_FILES[@]} > 0)); then
        fix_run_fixer
      fi
    done
    pgh_progress_stop

    # Restage only the files a fixer changed.
    fix_hash_files "${cand[@]}"
    after_hashes=("${FIX_HASHES[@]}")
    count=${#cand[@]}
    for ((j = 0; j < count; j++)); do
      if [[ ${before_hashes[j]} != "${after_hashes[j]}" && -e ${cand[j]} ]]; then
        changed+=("${cand[j]}")
      fi
    done
    i=0
    while ((i < ${#changed[@]})); do
      git add -- "${changed[@]:i:FIX_BATCH}"
      i=$((i + FIX_BATCH))
    done
  fi

  if ((${#skipped[@]} > 0)); then
    for f in "${skipped[@]}"; do
      printf 'pg-hooks: fix skipped %s: it has staged and unstaged changes. Run: git add %q && pg-hooks fix (or git restore --staged %q)\n' \
        "$f" "$f" "$f" >&2
    done
    return "$PGH_SKIPPED"
  fi
  return 0
}

# --- dispatch ----------------------------------------------------------------

if [[ $# -eq 0 ]]; then
  show_help
  exit 0
fi

cmd=$1
shift
case $cmd in
-h | --help | help)
  show_help
  exit 0
  ;;
status) cmd_status "$@" ;;
list) cmd_list "$@" ;;
explain) cmd_explain "$@" ;;
run) cmd_run "$@" ;;
fix) cmd_fix "$@" ;;
*)
  printf 'pg-hooks: unknown command: %s\n\n' "$cmd" >&2
  show_help >&2
  exit "$PGH_USAGE"
  ;;
esac
