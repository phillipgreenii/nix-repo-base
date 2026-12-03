# shellcheck shell=bash
# update-locks-lib.bash — Shared library for consumer-side update-locks.sh
# scripts. Provides isolated step execution with per-step commits + rollback.
# Sources update-cache-lib.bash for caching support.
#
# =================================================================
# CONTRACT (referenced by consumer scripts via the named anchors below)
# =================================================================
#
# This contract documents the behaviors consumer update-locks.sh scripts AND
# verifiers (e.g. nix-overlay's verify-provenance.sh) depend on. The producer
# (nix-repo-base) preserves these behaviors across refactors.
#
# Consumed at HEAD: there is NO UL_LIB_VERSION constant; the consumer's
# pin of nix-repo-base IS the version contract. Consumers that need a
# behavior change update their pin and their script together.
#
# -----------------------------------------------------------------
# ul_setup <project-name> <script-dir>
# -----------------------------------------------------------------
# ANCHOR: ul_setup-fsmonitor-disable
#   Disables core.fsmonitor for the duration of the run through git's
#   environment config (GIT_CONFIG_COUNT/KEY_n/VALUE_n, appended after any
#   entries the caller already set). Env entries outrank every config file, and
#   every child git (nix, pg-hooks, the steps) inherits them, so NO git config
#   file is written: there is nothing to restore on exit and no way for a killed
#   run to leave a repo-local pin behind. The running daemon is stopped only when
#   fsmonitor was actually active (boolean-true, yes/on/1 included). A stale
#   .git/fsmonitor--daemon.ipc socket is removed unconditionally, since it breaks
#   flake evaluation regardless of the current config.
#
# ANCHOR: ul_setup-pre-commit-install
#   Ensures the per-clone hook bundle is installed and current BEFORE the
#   clean-tree gate — it evaluates the flake, so it must run after fsmonitor is
#   disabled. Builds .#install-pre-commit-hooks (skipping silently when the
#   flake declares none), then branches on `pg-hooks status --porcelain`:
#   reinstall a stale/broken/relocated/missing bundle from the canonical clone,
#   only report from a linked worktree, and continue with a notice when
#   pg-hooks is absent. The bundle lives under the git common dir, never in the
#   working tree, so it stays invisible to the gate.
#
# ANCHOR: ul_setup-clean-tree-gate
#   Asserts `git status --porcelain --untracked-files=normal` is empty: tracked
#   modifications, staged changes, AND non-ignored UNTRACKED files all fail the
#   gate (ignored files are excluded).
#   Exits 1 with a git status --short dump on a dirty tree.
#
# ANCHOR: ul_setup-full-cleanup-trap
#   AFTER the gate passes, arms the full cleanup trap (_ul_cleanup) which rolls
#   back per-step failures on EXIT/INT/TERM. No trap is armed before the gate.
#
# -----------------------------------------------------------------
# ul_run_step <step-name> <commit-msg> <cmd...>
# -----------------------------------------------------------------
# ANCHOR: ul_run_step-cache-skip
#   If the per-step stamp (.update-locks/steps/<step-name>) is within the
#   step's time window (set by UL_TTL_* env or the step's own configuration),
#   ul_should_run returns false and the step is skipped (_UL_STEPS_SKIPPED
#   increments).
#
# ANCHOR: ul_run_step-dirty-tree-fatal
#   Asserts clean tree before invoking <cmd> via `git status --porcelain
#   --untracked-files=normal` (untracked included). A dirty tree here is FATAL
#   (exits 1) — it means a prior step's commit attempt failed silently.
#
# ANCHOR: ul_run_step-success-commit
#   On <cmd> exit 0 AND content changed: runs nix fmt, refreshes the
#   hook bundle if this step's own changes touched flake.lock
#   (see ANCHOR ul_run_step-pre-commit-refresh), stages all, writes stamp,
#   commits ONE commit with <commit-msg>. On <cmd> exit 0 AND no content
#   changed: writes stamp, commits stamp-only.
#
# ANCHOR: ul_run_step-pre-commit-refresh
#   If a step's own changes (still uncommitted at this point) modified
#   flake.lock -- e.g. the canonical "nix-flake-update" step's `nix flake
#   update` -- _ul_commit_updated re-runs _ul_ensure_pre_commit_hooks before
#   committing. ul_setup's own install (ANCHOR ul_setup-pre-commit-install)
#   runs ONCE, before any step, against whatever lock was checked out at the
#   START of the run; a step that bumps the lock mid-run leaves the bundle
#   built from the OLD lock (its stamp covers flake.lock, so `pg-hooks status`
#   reports it stale). The commit this function makes fires the repo's git
#   hooks against that bundle -- if the pinned formatter version differs from
#   what a fresh `nix fmt` (which resolves the JUST-bumped lock immediately)
#   just applied, a --fail-on-change treefmt hook can read that disagreement
#   as an "unexpected change" on a file the fresh nix fmt already formatted
#   correctly (bd pg2-vayo4). Refreshing here, before this commit, keeps the
#   bundle a step's own commit fires hooks against synced with the lock that
#   same step just bumped.
#
# ANCHOR: ul_run_step-deferred
#   On <cmd> exit $UL_RC_ATTEMPTED (75 = EX_TEMPFAIL): rolls back content
#   (git reset --hard HEAD; git clean -fd), writes stamp, commits stamp-only
#   with message "update-locks: <step-name> attempted, no update applied".
#   The deferral counts toward _UL_STEPS_DEFERRED, not _UL_STEPS_FAILED, and
#   ul_finalize does NOT exit non-zero solely due to deferrals.
#
# ANCHOR: ul_run_step-fail-rollback
#   On any other non-zero exit, the step's captured stderr is classified by
#   ul_classify_step_failure into resource | transient | hard (see ANCHOR
#   ul-classify-step-failure). All three roll back content first, then:
#     - transient: write NO stamp, count _UL_STEPS_TRANSIENT, keep the run
#       passing (retried next run — a transient external-source failure means we
#       never learned whether an update exists).
#     - resource: print an actionable message and `exit $UL_RC_ABORT` (77),
#       aborting update-locks.sh so pn stops the whole run (every remaining repo
#       would fail identically). See ADR 0020.
#     - hard: record the step in _UL_FAILED_STEPS, commit nothing; ul_finalize
#       exits 1 with the list of failed step names.
#
# ANCHOR: ul_run_step-step-result-line
#   Every ul_run_step prints ONE stdout line once the step's outcome is known
#   and after its commit:
#     UL_STEP name=<step> outcome=<o> start_ms=<epoch ms> ms=<integer ms>
#   <step> matches ^[A-Za-z0-9._-]+$. <o> is ok | skipped | deferred | transient
#   | failed | aborted. `failed` covers a hard command failure, a rejected step
#   commit, a rejected deferred stamp-only commit, and the dirty-tree FATAL path
#   (printed before `exit 1`); `aborted` is printed before the resource-abort
#   exit. start_ms is taken before the stamp check; ms covers the command plus
#   its commit. Precision is milliseconds from EPOCHREALTIME (bash 5), or whole
#   seconds (start_ms ends in 000) on bash 3.2, which has no EPOCHREALTIME. The
#   brew skip path in ul_brew_lock_update_step prints a `skipped` line too. A lib
#   that predates this contract prints none; the reader treats that as "no step
#   data". UL_STEP lines are additive: the last UL_RESULT line stays last
#   (ADR 0020).
#
# ANCHOR: ul-classify-step-failure
#   ul_classify_step_failure <stderr_file> echoes resource | transient | hard.
#   CONSERVATIVE: only unambiguous signatures leave "hard" (a false "transient"
#   silently skips a real update). Precedence order: ENOSPC → resource; a
#   definitive-hard allowlist (HTTP 4xx, hash/provenance mismatch, signature
#   failures, OOM, "builder for … failed") → hard; a transport-scoped network
#   allowlist → transient; default → hard. Hard is matched BEFORE transient so a
#   genuine failure that co-occurs with a transient retry blip stays hard.
#
# -----------------------------------------------------------------
# ul_reexec_in_dev_shell
# -----------------------------------------------------------------
# ANCHOR: ul_reexec-already-in-shell
#   If $IN_NIX_SHELL is set: prints a notice on stderr and returns 0 (no
#   re-exec). Caller continues in the same process.
#
# ANCHOR: ul_reexec-enter-dev-shell
#   Otherwise: enters nix develop "${UL_FLAKE_DIR:-<script dir>}" --command
#   bash -c '...' ONCE with the original $0 + $@. The dev shell entered defaults
#   to the calling script's directory (correct for a flake at the repo root); a
#   consumer whose flake lives in a subdirectory exports UL_FLAKE_DIR pointing at
#   it (e.g. homelab sets UL_FLAKE_DIR="${SCRIPT_DIR}/nix") so `nix develop`
#   resolves the flake instead of erroring "not part of a flake". A sentinel file
#   distinguishes "shell never started" (file still present after nix exits —
#   e.g. broken/absent flake, or a devShell that cannot build on this host) from
#   "shell ran the script" (file removed by inner shell).
#
# ANCHOR: ul_reexec-fallback-on-broken-flake
#   If the shell never started, prints a warning and returns 0 so the script
#   can still run with host tooling. The nix develop invocation is errexit-guarded
#   (|| rc=$?) so this fallback fires even though consumer scripts run under
#   set -e — otherwise a failing `nix develop` would abort the script before the
#   sentinel check. nix's own stderr is left visible so the user can fix the flake.
#
# ANCHOR: ul_reexec-self-repair-nrb-rev-fallback
#   Propagates UL_LIB_DIR (when set) into the in-shell re-run so the inner
#   process reuses the resolved lib instead of re-resolving via
#   determine-ul-lib-dir. Consumers' update-locks.sh resolve NRB_REV from
#   their flake.lock with a fallback to unpinned HEAD; the unpinned-HEAD
#   fallback is the LAST-RESORT self-repair path used when the consumer's
#   own pinned nix-repo-base is unbuildable (e.g. corrupt flake.lock during
#   recovery).
#
# -----------------------------------------------------------------
# ul_finalize
# -----------------------------------------------------------------
# ANCHOR: ul_finalize-summary
#   Prints a summary line (Ran / Passed / Upgraded / Deferred / Failed / Skipped)
#   followed by per-upgrade detail lines for each step that produced content
#   changes (extracted by _ul_record_upgrade).
#
# ANCHOR: ul_finalize-prune
#   Before the summary, removes (and commits the removal of) any stamp under
#   .update-locks/steps/ whose step name was not passed to ul_run_step in this
#   run; the summary lists them under "Pruned stamps of unregistered steps".
#   Prunes nothing when any step failed or no step was registered (see
#   _ul_prune_stale_stamps for the full partial-run rule).
#
# ANCHOR: ul_finalize-exit-code
#   Exits 0 if _UL_STEPS_FAILED is 0; exits 1 with the failed step list
#   otherwise. Deferrals AND transient rollbacks do NOT contribute to a non-zero
#   exit (a resource abort exits earlier, from ul_run_step, with UL_RC_ABORT).
#
# -----------------------------------------------------------------
# ul_refresh_action_pins [--pin-mutable] [--workflows-dir DIR]
# -----------------------------------------------------------------
# ANCHOR: ul_refresh_action_pins
#   A STEP COMMAND (run it as `ul_run_step <name> <msg> ul_refresh_action_pins`),
#   defined in the sibling update-action-pins-lib.bash, which this lib sources.
#   Refreshes `uses: owner/repo@<40-hex> # <ref>` pins in .github/workflows to the
#   current commit of <ref> (annotated tags peeled), keeping the comment; mutable refs
#   are reported, not rewritten, unless --pin-mutable; unresolvable refs exit 3 and
#   write nothing. Full contract at the top of update-action-pins-lib.bash (bead pg2-ehu9q).
#
# -----------------------------------------------------------------
# ul_brew_lock_update_step / ul_brew_lock_update
# -----------------------------------------------------------------
# ANCHOR: ul_brew_lock_update
#   The shared Homebrew lock-refresh step (bead pg2-msa2h; design "Question 3:
#   Update-Flow Integration" and ADR 0060 in nix-personal). A consumer whose repo
#   declares Homebrew entries runs, after ul_setup:
#
#     export UL_BREW_LOCK_FILE="darwin/homebrew/brew.lock.json"      # lock to write
#     export UL_BREW_DECLARED_FILE="darwin/homebrew/brew.declared.json"
#     ul_brew_lock_update_step      # or: ul_brew_lock_update_step "<commit msg>"
#
#   The step runs `brew update` (CATALOG ONLY), then `brew-lock generate --lock
#   $UL_BREW_LOCK_FILE --declared $UL_BREW_DECLARED_FILE`, which rewrites the lock
#   from the local catalog with read-only `brew info --json=v2`. ul_run_step then
#   commits the lock diff (plus the stamp) for review.
#
#   Consumer contract (this lib takes NO flake-input dependency on the repo that
#   ships brew-lock; the declaring repo supplies everything through the env):
#     UL_BREW_LOCK_FILE        REQUIRED. Lock file to (re)write, relative to the repo root
#                              (the cwd after ul_setup) or absolute.
#     UL_BREW_DECLARED_FILE    REQUIRED. JSON {"formulae": [...], "casks": [...]} naming
#                              the declared entries (the brew-lock `--declared` format).
#                              The declaring repo is responsible for producing it.
#     UL_BREW_ALLOW_NO_CHECK   Optional, space-separated cask names passed as
#                              `--allow-no-check NAME` (a cask whose catalog entry has no
#                              checksum is otherwise refused). The operator's call per cask.
#     UL_BREW_BIN              brew executable (default: brew, from PATH).
#     UL_BREW_LOCK_BIN         brew-lock executable (default: brew-lock, from PATH).
#   A missing UL_BREW_LOCK_FILE / UL_BREW_DECLARED_FILE is a consumer bug: the step
#   fails (exit 2) instead of silently skipping.
#
#   SKIPS (ul_brew_lock_update_step returns 0, prints why, runs NOTHING, writes no
#   stamp, makes no commit, counts toward "Skipped"):
#     - UL_CI_MODE=true         (CI is Linux with no Homebrew; --ci sets it)
#     - brew not found          (a host tool, not a nix dependency; ADR 0020)
#     - brew-lock not found     (the generator is not on PATH on this machine)
#   The skip decision is made in the calling shell, BEFORE ul_run_step, because a
#   command run under ul_run_step executes in a subshell that cannot update the
#   run counters, and because a skipped no-op must not consume the step's stamp.
#
#   NEVER installs or upgrades software: the only brew mutation is `brew update`.
#
#   ROLLBACK CAVEAT (residual risk R5, MUST stay documented here): `brew update`
#   mutates machine-global state OUTSIDE git. If ul_run_step rolls the step back
#   (git reset --hard after a failed `nix fmt` or commit, a failed brew-lock, an
#   interrupt) the lock file reverts but the Homebrew catalog does NOT. The
#   activation gate then sees catalog != lock and skips new installs and upgrades
#   (fail closed) until the next successful run of this step re-locks the catalog.
#   A rolled-back run is therefore safe but leaves installs frozen, not wrong.
#
#   RESIDUAL RISK FOR THE IT AUDIT (accepted, operator ruling OQ4 / ADR 0060 R1):
#   `brew update` also updates HOMEBREW'S OWN CODE (its git checkout), which no lock
#   file can pin. It is operator-initiated at update time, never at apply time. No
#   other IT-audit / residual-risk list exists in this repo, so this entry is the
#   record here; the IT-audit record MUST list it.
#
# -----------------------------------------------------------------
# Exit codes used by step commands invoked under ul_run_step
# -----------------------------------------------------------------
# ANCHOR: ul-exit-codes
#   0                  = success (commit content if any, else stamp-only)
#   $UL_RC_ATTEMPTED (75) = valid attempt, no update applied (deferred; stamp written)
#   any other non-zero = failure; ul_classify_step_failure then decides:
#                          transient → rollback, no stamp, run stays green (retry)
#                          resource  → update-locks.sh exits $UL_RC_ABORT (77), run aborts
#                          hard      → rollback, record failure, ul_finalize exits 1
# ANCHOR: ul-abort-exit-code
#   $UL_RC_ABORT (77) = environmental/resource abort emitted by update-locks.sh
#   itself (ENOSPC step, or unhealthy nix daemon in ul_setup). pn recognizes it
#   as ulExitAbort and stops the whole workspace run. See ADR 0020.
#
# =================================================================

_UL_LOCKS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Sibling lib: ul_refresh_action_pins, the shared GitHub Action SHA-pin refresh step
# (bead pg2-ehu9q). Sourced here so every consumer of this lib gets it.
# shellcheck disable=SC1091  # path resolved at runtime
source "${_UL_LOCKS_LIB_DIR}/update-action-pins-lib.bash"

# Exit code a step returns to mean "valid attempt, no update applied" — roll
# back content but record the timestamp (so it isn't retried until the window
# expires) and keep the run passing. 75 = EX_TEMPFAIL: clear of generic 1/2 and
# of Nix's 100/101, so a real tool failure is never misread as a deferral.
UL_RC_ATTEMPTED=75
ul_attempted() { exit "$UL_RC_ATTEMPTED"; }

# Sentinel exit code update-locks.sh uses to abort the whole run for an
# environmental / resource-exhaustion failure (out of disk, unhealthy nix
# daemon). Unlike a per-step failure, it means every remaining repo would fail
# identically, so pn stops the run rather than marching on. Distinct from 75
# (per-step deferral), generic 1/2, and Nix's 100/101; recognized on the Go side
# as ulExitAbort. See ADR 0020.
UL_RC_ABORT=77

# Classify a FAILED step's captured stderr into one of: resource | transient | hard.
# CONSERVATIVE by design: only UNAMBIGUOUS signatures map away from "hard", because
# a false "transient" silently skips a real update — worse than a visible failure
# (same philosophy as the opt-in 75 deferral above). Pure: reads the file only, no
# git/nix/network. See ADR 0020 for the signature policy.
ul_classify_step_failure() {
  local stderr_file="$1"
  [[ -r $stderr_file ]] || {
    echo hard
    return 0
  }

  # Resource exhaustion FIRST — it must win over any co-occurring network noise,
  # since deferring is pointless when the disk is full (every later step/repo hits
  # it too). ONLY disk (ENOSPC): OOM is handled as a hard signal below.
  if grep -qiE 'No space left on device|ENOSPC' "$stderr_file" 2>/dev/null; then
    echo resource
    return 0
  fi

  # Definitive HARD signatures SECOND — these WIN over any co-occurring transient
  # line. A retry-heavy run often logs a transient blip (a network retry) and THEN
  # hits a genuine failure (broken pin, hash mismatch, build error) in the same
  # step; classifying that step transient would silently skip a real update. So we
  # match unambiguous genuine-failure signatures before the transient allowlist.
  # Erring toward hard is the SAFE direction (a visible failure, which the policy
  # explicitly prefers over a false deferral). See ADR 0020.
  local hard_re
  hard_re='HTTP error 4[0-9][0-9]|returned error: 4[0-9][0-9]'     # broken pin (4xx), not 5xx
  hard_re+='|hash mismatch|does not match'                         # FOD / provenance mismatch
  hard_re+='|refusing to verify'                                   # verify-provenance TOCTOU guard
  hard_re+='|(cosign|attestation|verify-blob|gpg|signature).*fail' # provenance/signature failures
  hard_re+='|cannot allocate memory'                               # OOM (ambiguous → visible failure)
  hard_re+='|builder for .* failed'                                # genuine nix build failure
  if grep -qiE "$hard_re" "$stderr_file" 2>/dev/null; then
    echo hard
    return 0
  fi

  # Transient external-source / connectivity failures from nix, curl, git, go, uv.
  # Transport-scoped so a package's own log text is not misread as a fetch failure;
  # 5xx/timeouts defer, 4xx (above) does not. Extend deliberately (ADR 0020).
  local net_re
  net_re='Could not resolve host'
  net_re+='|Temporary failure in name resolution'
  net_re+='|TLS handshake timeout|handshake timed out'
  net_re+='|Failed to connect to [^ ]+ port'
  net_re+='|connect: (connection refused|network is unreachable|operation timed out|no route to host)'
  net_re+='|dial tcp .*(i/o timeout|connection refused|no such host|network is unreachable)'
  net_re+='|read: connection reset by peer'
  net_re+='|unable to download .*: (Couldn|Timeout|Connection|SSL|Resolving|Failed to connect)'
  net_re+='|HTTP error 5[0-9][0-9]|The requested URL returned error: 5[0-9][0-9]'
  net_re+='|429 Too Many Requests'
  # git remote transients (a persistent auth failure prints different text and
  # falls through to hard; these are disconnect/timeout signatures only)
  net_re+='|The remote end hung up unexpectedly'
  net_re+='|RPC failed; (curl|HTTP|result)'
  net_re+='|early EOF'
  net_re+='|fetch-pack: unexpected disconnect'
  net_re+='|ssh: connect to host .* (Connection|Operation) '
  if grep -qiE "$net_re" "$stderr_file" 2>/dev/null; then
    echo transient
    return 0
  fi

  echo hard
}

_UL_STEPS_RAN=0
_UL_STEPS_SUCCEEDED=0
_UL_STEPS_FAILED=0
_UL_STEPS_SKIPPED=0
_UL_STEPS_DEFERRED=0
_UL_STEPS_TRANSIENT=0
_UL_FAILED_STEPS=()
_UL_UPGRADED_STEPS=()
_UL_UPGRADE_NOTES=()
_UL_REGISTERED_STEPS=()
_UL_SCRIPT_DIR=""
_UL_CHILD_PID=""
_UL_CAUGHT_SIGNAL=""
# Per-step stderr capture (set by ul_run_step). Module-level so _ul_cleanup can
# remove the temp file + fifo and reap the tee on an interrupted run.
_ul_step_err_file=""
_ul_err_fifo=""
_ul_tee_pid=""

_ul_cleanup() {
  local signal="${1:-EXIT}"
  _UL_CAUGHT_SIGNAL="$signal"

  # Kill running child if any
  if [[ -n $_UL_CHILD_PID ]] && kill -0 "$_UL_CHILD_PID" 2>/dev/null; then
    kill -TERM "$_UL_CHILD_PID" 2>/dev/null
    wait "$_UL_CHILD_PID" 2>/dev/null || true
  fi
  _UL_CHILD_PID=""

  # Reap the stderr-capture tee and remove its fifo + capture file. The tee
  # normally exits on its own once the killed child closes fd2 (EOF); this just
  # guarantees no stray process/temp survives an interrupted run.
  if [[ -n $_ul_tee_pid ]] && kill -0 "$_ul_tee_pid" 2>/dev/null; then
    kill -TERM "$_ul_tee_pid" 2>/dev/null
    wait "$_ul_tee_pid" 2>/dev/null || true
  fi
  _ul_tee_pid=""
  [[ -n $_ul_err_fifo ]] && rm -f "$_ul_err_fifo"
  _ul_err_fifo=""
  [[ -n $_ul_step_err_file ]] && rm -f "$_ul_step_err_file"
  _ul_step_err_file=""

  # Clean dirty git state. This trap is armed only AFTER the ul_setup gate, which
  # guarantees no pre-existing non-ignored untracked files, so the porcelain check
  # + `git clean -fd` here target step-created files only (bead pg2-31h9y).
  if [[ -n $_UL_SCRIPT_DIR ]] && [[ -d "$_UL_SCRIPT_DIR/.git" ]]; then
    cd "$_UL_SCRIPT_DIR" 2>/dev/null || true
    if [[ -n "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ]]; then
      git reset --hard HEAD 2>/dev/null || true
      git clean -fd 2>/dev/null || true
    fi
  fi

  # Exit with 128+signum so parent sees signal-like exit status
  if [[ $signal != "EXIT" ]]; then
    trap - "$signal" EXIT
    exit $((128 + $(kill -l "$signal")))
  fi
}

# Turn git's fsmonitor off for the rest of this process and everything it spawns,
# WITHOUT writing any git config. GIT_CONFIG_COUNT/KEY_n/VALUE_n is git's env form
# of `-c`: it outranks the repo-local, global, system and includeIf config files,
# and every child git (nix, pg-hooks, the steps) inherits it. So there is nothing
# to restore on exit, and a SIGKILLed run cannot leave a repo-local pin behind
# (the drift class of beads pg2-znsmo / pg2-pi5u1, which the old
# `git config core.fsmonitor false` + restore dance risked).
#
# The entry is APPENDED after any GIT_CONFIG_* the caller already exported (a
# non-numeric COUNT counts as 0), same shape as modules/pg-hooks/pg-hooks-run.
# An unconditional override is deliberate: a hook-path fsmonitor runs no native
# daemon, so forcing it off for one update run is harmless, and gating on the
# effective value would only re-introduce a config read for no benefit.
#
# The env var stops git CLIENTS from using a daemon; it does not stop one that is
# already running, nor remove a stale socket. So when fsmonitor was actually
# active (boolean-true; --type=bool also normalises yes/on/1) the running daemon
# is stopped, and the socket is removed UNCONDITIONALLY: a socket left by an
# earlier crashed run makes `nix flake` import fail with "unsupported type" even
# when fsmonitor is already off.
#
# Scope: the override covers this process and its descendants only. A git run by
# an unrelated process in the same repo during the run (an editor, a sibling
# pn/agent session) still sees the repo's own setting and may respawn the daemon
# and its socket; the socket removal below happens once, at setup.
_ul_disable_fsmonitor() {
  local was_active=false n
  # Probe BEFORE exporting the override below: afterwards the effective value is
  # always false and the running daemon would never be stopped.
  if [[ "$(git config --type=bool --get core.fsmonitor 2>/dev/null)" == "true" ]]; then
    was_active=true
  fi

  n=${GIT_CONFIG_COUNT:-0}
  [[ $n =~ ^[0-9]+$ ]] || n=0
  n=$((10#$n)) # base 10: bash would read a zero-padded "08" as invalid octal
  export "GIT_CONFIG_KEY_$n=core.fsmonitor" "GIT_CONFIG_VALUE_$n=false"
  export GIT_CONFIG_COUNT=$((n + 1))

  if [[ $was_active == "true" ]]; then
    git fsmonitor--daemon stop 2>/dev/null || true
  fi
  rm -f .git/fsmonitor--daemon.ipc
}

# Per-clone hook bundle state (spec 5.3/7.1/7.4): print the `state=`
# value of `pg-hooks status --porcelain`, or nothing when pg-hooks is not on
# PATH or prints no state (a machine before `pn workspace apply`). The
# exit code of `status` carries the state too (14 stale, 15 unreachable, ...) and
# is deliberately ignored: callers branch on the parsed value, never on prose
# or on the code.
_ul_hook_bundle_state() {
  _ul_hook_bundle_key state
}

# _ul_hook_bundle_key <key>: print the value of <key>= from `pg-hooks status
# --porcelain`, or nothing when pg-hooks is absent or prints no such key (an
# older pg-hooks has no hooks=). Scans every line: the order of keys is not part
# of the contract.
_ul_hook_bundle_key() {
  command -v pg-hooks >/dev/null 2>&1 || return 0
  local key=$1 out line
  out=$(pg-hooks status --porcelain 2>/dev/null || true)
  while IFS= read -r line; do
    if [[ $line == "$key"=* ]]; then
      printf '%s\n' "${line#"$key"=}"
      return 0
    fi
  done <<<"$out"
  return 0
}

# True in a linked git worktree (git dir differs from the common dir). The
# bundle installer refuses a linked worktree without --private, so update-locks
# never installs a bundle from one: it reports and leaves the shared bundle.
_ul_in_linked_worktree() {
  local gd cd_
  gd=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  cd_=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [[ $gd != "$cd_" ]]
}

# --- nix telemetry: run nix under pg-nix-log-wrapped (pg2-2i29w, ADR 0028/0030) ---
#
# `pn` exports TRACEPARENT (the update-locks.sh pn.exec span) to this script and,
# when telemetry is on and the wrapper is usable, PN_NIX_LOG_WRAPPER (its
# absolute path; the wrapper is deliberately not on PATH) and
# PN_NIX_LOG_SPOOL_DIR. Routing this script's own nix calls through
# pg-nix-log-wrapped makes their nix.invocation spans nest under that span in the
# pn.verb trace; a bare nix emits none.
#
# _ul_nix_wrap_prefix fills _UL_NIX_PREFIX with the argv that goes IN FRONT of
# `nix`, or leaves it EMPTY, and an empty prefix is the contract that nothing
# changes: the caller then runs exactly the bare `nix ...` it ran before, with
# the same argv, stdio and exit status (fail open, byte-identical). It is empty
# unless ALL of these hold:
#   - TRACEPARENT is non-empty (a standalone run has no trace to join);
#   - telemetry is not forced off (PG_NIX_LOG_DISABLE=1|true, OTEL_SDK_DISABLED=true);
#   - a wrapper is found: PN_NIX_LOG_WRAPPER if it names an executable file, else
#     pg-nix-log-wrapped on PATH.
# The wrapper itself fails open too (no spool directory, unwritable log dir, ...): it
# then execs nix unmodified with empty stderr.
#
# REDUNDANT WHEN A SHIM IS ON PATH: with the pg-nix-shim home-manager module
# applied, a bare `nix` is already the shim and is observed without any prefix.
# This path is kept working on purpose: a script run outside a login
# environment may not have the shim on PATH, and the explicit call carries
# TRACEPARENT. The two do not double-count (the explicit call sets the guard
# the shim honours).
_UL_NIX_PREFIX=()
_ul_nix_wrap_prefix() {
  _UL_NIX_PREFIX=()
  [[ -n ${TRACEPARENT:-} ]] || return 0
  case ${PG_NIX_LOG_DISABLE:-} in 1 | true | TRUE | True) return 0 ;; esac
  case ${OTEL_SDK_DISABLED:-} in true | TRUE | True) return 0 ;; esac
  local wrapper="${PN_NIX_LOG_WRAPPER:-}"
  if [[ -z $wrapper || ! -f $wrapper || ! -x $wrapper ]]; then
    wrapper="$(command -v pg-nix-log-wrapped 2>/dev/null)" || return 0
    [[ -f $wrapper && -x $wrapper ]] || return 0
  fi
  _UL_NIX_PREFIX=("$wrapper")
  if [[ -n ${PN_NIX_LOG_SPOOL_DIR:-} ]]; then
    _UL_NIX_PREFIX+=(--otel-spool-dir "$PN_NIX_LOG_SPOOL_DIR")
  fi
  _UL_NIX_PREFIX+=(--)
}

# ul_nix ARGS...: run `nix ARGS...`, under the wrapper when _ul_nix_wrap_prefix
# finds one. Same argv, stdio and exit status either way.
ul_nix() {
  _ul_nix_wrap_prefix
  if [[ ${#_UL_NIX_PREFIX[@]} -gt 0 ]]; then
    "${_UL_NIX_PREFIX[@]}" nix "$@"
  else
    nix "$@"
  fi
}

_ul_ensure_pre_commit_hooks() {
  # Does the flake declare install-pre-commit-hooks? --no-link avoids polluting
  # the project dir. Distinguish "flake does not declare the attribute" (a
  # legitimate silent skip) from a genuine build failure, which was previously
  # swallowed by a blanket `|| return 0` (pg2-k8a6i): a real failure is now
  # surfaced instead of hiding a broken hook install.
  local errfile err
  errfile=$(mktemp)
  if ! ul_nix build .#install-pre-commit-hooks --no-link 2>"$errfile"; then
    err=$(<"$errfile")
    rm -f "$errfile"
    if [[ $err == *"does not provide attribute"* ]]; then
      return 0 # attribute not declared -> nothing to install
    fi
    echo "==> warning: 'nix build .#install-pre-commit-hooks' failed (not an attr-missing error); skipping hook install:" >&2
    printf '%s\n' "$err" >&2
    return 0
  fi
  rm -f "$errfile"

  # The per-clone hook bundle is the only hook mechanism; `pg-hooks status
  # --porcelain` decides. The bundle stamp covers flake.lock, flake.nix (or the
  # repo's hooksFile in its place) and the repo's stampPaths, so a lock bump surfaces as `stale` and no separate
  # derivation-path marker is needed.
  #   present      -> nothing to do.
  #   stale, broken, relocated, missing
  #                -> reinstall from the canonical clone; from a linked worktree
  #                   only report (the installer refuses a worktree without
  #                   --private, and the shared bundle keeps serving it).
  #   unreachable  -> report; the fix is operator-only (core.hooksPath).
  #   no state (pg-hooks not on PATH) -> report and continue: a missing bundle
  #                   or pg-hooks never blocks an update (R3).
  local bundle_state
  bundle_state=$(_ul_hook_bundle_state)
  if [[ -z $bundle_state ]]; then
    echo "==> warning: pg-hooks not installed on this machine; hooks not checked (ask the operator to run 'pn workspace apply')" >&2
    return 0
  fi
  echo "==> hook bundle state: ${bundle_state}"
  # hooks=n/a means pg-hooks does not apply to this clone (not-enrolled: no
  # flake, or opted out): nothing to install. An older pg-hooks prints no
  # hooks= key; the state-name mapping below is the fallback.
  local hooks_key
  hooks_key=$(_ul_hook_bundle_key hooks)
  if [[ $hooks_key == "n/a" ]]; then
    echo "==> pg-hooks does not apply to this clone (${bundle_state}); not installing hooks"
    return 0
  fi
  case $bundle_state in
  not-enrolled)
    echo "==> pg-hooks does not apply to this clone (${bundle_state}); not installing hooks"
    ;;
  stale | broken | relocated | missing)
    if _ul_in_linked_worktree; then
      echo "==> hook bundle is ${bundle_state} in a linked worktree; not reinstalling from here (the shared bundle in the canonical clone serves it: run the installer there)"
      return 0
    fi
    echo "==> hook bundle ${bundle_state}, reinstalling..."
    ul_nix run .#install-pre-commit-hooks
    ;;
  unreachable)
    echo "==> warning: git does not run hooks from the common hooks dir (operator-only fix: see 'pg-hooks status')" >&2
    ;;
  esac
  return 0
}

# Re-exec the calling script inside its flake's devShells.default if possible.
# Safe to call from any update-locks.sh as the first thing after sourcing this lib.
# Behavior:
#   - If IN_NIX_SHELL is already set, prints a notice and returns 0 (no re-exec).
#   - Otherwise makes a SINGLE `nix develop ... --command bash` entry. A sentinel
#     file distinguishes the outcomes once nix returns:
#       * sentinel still present -> the dev shell never started (e.g. broken
#         flake); prints a warning and returns 0 so the script can still run
#         with host tooling (and the user can fix the flake).
#       * sentinel gone -> the script ran inside the shell; exits with its status.
#   - Exports UL_LIB_DIR (when set) so the in-shell re-run reuses it instead of
#     resolving determine-ul-lib-dir a second time.
ul_reexec_in_dev_shell() {
  local script="$0"
  local script_dir
  script_dir="$(cd "$(dirname "$script")" && pwd)"

  # The dev shell to enter. Defaults to the script's directory, which is correct
  # when the flake sits at the repo root. Consumers whose flake lives in a
  # subdirectory export UL_FLAKE_DIR pointing at it (e.g. homelab's nix/), so
  # `nix develop` resolves the flake rather than erroring "not part of a flake".
  local flake_dir="${UL_FLAKE_DIR:-$script_dir}"

  if [[ -n ${IN_NIX_SHELL:-} ]]; then
    echo "==> already in nix shell (IN_NIX_SHELL=$IN_NIX_SHELL); using current shell" >&2
    return 0
  fi

  if [[ -n ${UL_LIB_DIR:-} ]]; then
    export UL_LIB_DIR
  fi

  echo "==> entering dev shell at $flake_dir..." >&2

  local sentinel
  sentinel="$(mktemp)"
  # The in-shell command removes the sentinel as its first act, so its presence
  # afterward means we never entered the shell. The `|| rc=$?` guard is essential:
  # consumer scripts run under `set -e`, and a bare `nix develop` that fails
  # (absent/broken flake, or a devShell that cannot build on this host — e.g. a
  # devShell pulling in hooks pinned to another system) would otherwise abort the
  # script HERE, before the sentinel check, defeating the host-tools fallback.
  # nix's own stderr is left visible (not suppressed) so the real error is shown.
  local rc=0
  # shellcheck disable=SC2016  # $UL_DEVSHELL_SENTINEL and $@ are expanded by the inner shell, intentionally
  UL_DEVSHELL_SENTINEL="$sentinel" \
    ul_nix develop "$flake_dir" --command bash -c 'rm -f "$UL_DEVSHELL_SENTINEL"; exec bash "$@"' ul-reexec "$script" "$@" || rc=$?

  if [[ -e $sentinel ]]; then
    rm -f "$sentinel"
    echo "WARNING: nix develop failed at $flake_dir — falling back to system tools" >&2
    return 0
  fi
  rm -f "$sentinel"
  exit "$rc"
}

ul_setup() {
  local project_name="$1"
  local script_dir="$2"
  _UL_SCRIPT_DIR="$script_dir"

  # shellcheck disable=SC1091
  source "${_UL_LOCKS_LIB_DIR}/update-cache-lib.bash"
  ul_init "$project_name" "$script_dir"

  cd "$script_dir"

  # Disable fsmonitor before any flake evaluation — a live .ipc socket makes
  # `nix flake` import fail with "unsupported type". The pre-commit hook install
  # below evaluates the flake, so this is hoisted above the clean-tree gate.
  # The disable is env-only (see _ul_disable_fsmonitor), so no trap is armed
  # before the gate: _ul_cleanup's reset --hard / clean -fd must NOT run on an
  # early exit while the tree may still hold the user's uncommitted work.
  _ul_disable_fsmonitor

  # A wedged/unreachable nix daemon fails every repo identically, so treat it as
  # an environmental abort (UL_RC_ABORT) — pn then stops the whole run instead of
  # marching into the same wall. ul_check_nix_daemon already printed actionable
  # guidance (update-cache-lib.bash). No cleanup trap is armed yet, so exiting
  # here leaves the working tree untouched.
  ul_check_nix_daemon || {
    echo "Aborting update: nix daemon is unhealthy." >&2
    exit "$UL_RC_ABORT"
  }

  # Ensure the pre-commit hook binary is installed/current BEFORE the clean-tree
  # gate — it evaluates the flake, so it must run after fsmonitor is disabled
  # above. The bundle lives under the git common dir, so installing it never
  # touches the working tree and cannot trip the gate below.
  _ul_ensure_pre_commit_hooks

  # Gate on `git status --porcelain --untracked-files=normal` (NOT git diff):
  # git diff is tracked-only, so a pre-existing UNTRACKED user file would pass
  # and then be swept into a step commit by `git add -A` (_ul_commit_updated) or
  # destroyed by a rollback `git clean -fd`. Porcelain also lists non-ignored
  # untracked files, matching `git clean -fd`'s scope, so a passing gate
  # guarantees the tree holds only step-created files thereafter. The explicit
  # --untracked-files=normal defeats a user's `status.showUntrackedFiles=no`
  # git config, which would otherwise silently reintroduce this bug. (Ignored
  # files are excluded by both porcelain and `git clean -fd`.)
  # Rejected alt (git add -u / tracked-only commit): steps legitimately create
  # new files that must commit (e.g. a first gomod2nix.toml). See bead pg2-31h9y.
  if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
    echo "ERROR: Working directory is not clean (tracked changes or untracked files present)."
    echo "       Commit, stash (git stash --include-untracked), or remove untracked files first."
    git status --short
    exit 1
  fi

  # Tree is clean of user changes — now safe to arm the full cleanup trap, which
  # rolls back per-step failures.
  trap '_ul_cleanup EXIT' EXIT
  trap '_ul_cleanup INT' INT
  trap '_ul_cleanup TERM' TERM

  _UL_STEPS_RAN=0
  _UL_STEPS_SUCCEEDED=0
  _UL_STEPS_FAILED=0
  _UL_STEPS_SKIPPED=0
  _UL_STEPS_DEFERRED=0
  _UL_STEPS_TRANSIENT=0
  _UL_FAILED_STEPS=()
  _UL_UPGRADED_STEPS=()
  _UL_UPGRADE_NOTES=()
  _UL_REGISTERED_STEPS=()
}

# Convert an EPOCHREALTIME value to whole epoch milliseconds. Strips every
# non-digit and divides, never splitting on the separator: bash formats
# EPOCHREALTIME with the locale's decimal separator (. or ,), and a zero-led
# fraction such as 089123 would be read as octal (same trap as the
# GIT_CONFIG_COUNT guard in _ul_disable_fsmonitor).
_ul_epochrealtime_to_ms() {
  local t=${1//[!0-9]/}
  echo $((10#$t / 1000))
}

# Current epoch milliseconds. Tests EPOCHREALTIME on every call (never caches
# the choice): bash 3.2, the dev-shell fallback path, has none, so it falls back
# to whole seconds x 1000.
_ul_now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    _ul_epochrealtime_to_ms "$EPOCHREALTIME"
  else
    echo $(($(date +%s) * 1000))
  fi
}

# _ul_emit_step_result <name> <outcome> <start_ms>: print the UL_STEP line on
# stdout (ANCHOR ul_run_step-step-result-line). Ends the interval now.
_ul_emit_step_result() {
  local name="${1//[!A-Za-z0-9._-]/_}" outcome="$2" start_ms="$3" end_ms
  end_ms="$(_ul_now_ms)"
  echo "UL_STEP name=${name} outcome=${outcome} start_ms=${start_ms} ms=$((end_ms - start_ms))"
}

ul_run_step() {
  local step_name="$1"
  local commit_msg="$2"
  shift 2

  if [[ $# -eq 0 ]]; then
    echo "FATAL: ul_run_step '${step_name}' requires a command"
    exit 1
  fi

  # Register the name BEFORE any skip/cache decision: a step that is skipped
  # because its stamp is fresh is still a registered step (ul_finalize prune).
  _UL_REGISTERED_STEPS+=("$step_name")

  # Taken before the stamp check so every outcome, skipped included, reports it
  # (ANCHOR ul_run_step-step-result-line).
  local _ul_start_ms _ul_outcome="ok"
  _ul_start_ms="$(_ul_now_ms)"

  if ! ul_should_run "$step_name"; then
    _UL_STEPS_SKIPPED=$((_UL_STEPS_SKIPPED + 1))
    _ul_emit_step_result "$step_name" skipped "$_ul_start_ms"
    return 0
  fi

  # Porcelain (untracked included) so a leftover untracked file — meaning a
  # prior step's commit failed silently — is also caught here. See pg2-31h9y.
  if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
    echo "FATAL: workspace dirty before step '${step_name}'. Stopping."
    git status --short
    _ul_emit_step_result "$step_name" failed "$_ul_start_ms"
    exit 1
  fi

  echo "==> ${step_name}..."
  _UL_STEPS_RAN=$((_UL_STEPS_RAN + 1))

  # A step whose command is `nix ...` runs under pg-nix-log-wrapped when one is
  # available (see _ul_nix_wrap_prefix); the prefix is empty otherwise, which
  # leaves "$@" exactly as the caller wrote it.
  if [[ $1 == nix ]]; then
    _ul_nix_wrap_prefix
    if [[ ${#_UL_NIX_PREFIX[@]} -gt 0 ]]; then
      set -- "${_UL_NIX_PREFIX[@]}" "$@"
    fi
  fi

  local rc=0
  local _ul_restore_e
  if [[ -o errexit ]]; then _ul_restore_e="set -e"; else _ul_restore_e="set +e"; fi
  set +e
  # The step runs in a backgrounded subshell so _UL_CHILD_PID lets the
  # EXIT/INT/TERM trap (_ul_cleanup) TERM and reap it for a clean rollback. This
  # does NOT SIGTTIN-hang a prompting step in the normal path (pg2-k8a6i):
  # update-locks.sh runs non-interactively (monitor mode off), so the subshell
  # shares the shell's process group and can read /dev/tty, while a step reading
  # plain stdin gets bash's async /dev/null. (A prompting step is an anti-pattern
  # here regardless — steps are meant to be non-interactive.)
  #
  # The step's stderr is captured for failure classification (ul_classify_step_failure)
  # while STILL streaming live to fd2 (pn tees fd2 into the terminal transcript). A
  # named fifo read by a tracked `tee` is race-free: the subshell's fd2 close makes
  # tee see EOF, and `wait "$_ul_tee_pid"` guarantees the capture file is complete
  # before we read it. `$!` still names the step subshell (backgrounded last), so
  # _UL_CHILD_PID and the SIGTERM path are unchanged; stdout is untouched (fd1).
  # Steps MUST be synchronous one-shot commands (the non-interactive contract
  # above): a step that backgrounds an fd2-inheriting process would hold the fifo
  # open and stall the flush wait.
  _ul_step_err_file="$(mktemp)"
  _ul_err_fifo="$(mktemp -u)"
  if mkfifo "$_ul_err_fifo" 2>/dev/null; then
    tee "$_ul_step_err_file" <"$_ul_err_fifo" >&2 &
    _ul_tee_pid=$!
    (
      set -e
      "$@"
    ) 2>"$_ul_err_fifo" &
    _UL_CHILD_PID=$!
    wait "$_UL_CHILD_PID"
    rc=$?
    _UL_CHILD_PID=""
    wait "$_ul_tee_pid" 2>/dev/null || true
    _ul_tee_pid=""
    rm -f "$_ul_err_fifo"
    _ul_err_fifo=""
  else
    # mkfifo unavailable — run without stderr capture (classifier then sees an
    # empty file → "hard", i.e. today's behavior). Never block the step on capture.
    : >"$_ul_step_err_file"
    (
      set -e
      "$@"
    ) &
    _UL_CHILD_PID=$!
    wait "$_UL_CHILD_PID"
    rc=$?
    _UL_CHILD_PID=""
  fi
  $_ul_restore_e

  if [[ $rc -eq 0 ]]; then
    if _ul_commit_updated "$step_name" "$commit_msg"; then
      _UL_STEPS_SUCCEEDED=$((_UL_STEPS_SUCCEEDED + 1))
    else
      _ul_outcome="failed"
    fi
  elif [[ $rc -eq $UL_RC_ATTEMPTED ]]; then
    git reset --hard HEAD 2>/dev/null || true
    git clean -fd 2>/dev/null || true
    if _ul_commit_stamp_only "$step_name"; then
      echo "  ⊘ Step '${step_name}' attempted — no update applied (deferred)"
      _UL_STEPS_DEFERRED=$((_UL_STEPS_DEFERRED + 1))
      _ul_outcome="deferred"
    else
      _ul_outcome="failed"
    fi
  else
    # Non-zero, non-deferral: classify the captured stderr. Rollback is common to
    # all three sub-cases; only the accounting (and abort) differs.
    local _ul_class
    _ul_class="$(ul_classify_step_failure "$_ul_step_err_file")"
    git reset --hard HEAD 2>/dev/null || true
    git clean -fd 2>/dev/null || true
    case "$_ul_class" in
    transient)
      # Transient external-source failure: roll back, write NO stamp (so it is
      # retried next run, not skipped until the TTL), keep the run passing.
      echo "  ⟳ Step '${step_name}' hit a transient external-source error — rolled back, will retry next run"
      _UL_STEPS_TRANSIENT=$((_UL_STEPS_TRANSIENT + 1))
      _ul_outcome="transient"
      ;;
    resource)
      # Resource exhaustion (disk full): every later step/repo would fail the
      # same way, so abort the whole run with the sentinel pn recognizes.
      echo "  ✗ Step '${step_name}' failed: out of a system resource (disk full)." >&2
      echo "     Free space, then re-run 'pn workspace update'. Aborting the run." >&2
      rm -f "$_ul_step_err_file"
      _ul_step_err_file=""
      _ul_emit_step_result "$step_name" aborted "$_ul_start_ms"
      exit "$UL_RC_ABORT"
      ;;
    *)
      _ul_outcome="failed"
      echo "  ✗ Step '${step_name}' failed (exit code ${rc})"
      _UL_STEPS_FAILED=$((_UL_STEPS_FAILED + 1))
      _UL_FAILED_STEPS+=("$step_name")
      ;;
    esac
  fi

  rm -f "$_ul_step_err_file"
  _ul_step_err_file=""
  _ul_emit_step_result "$step_name" "$_ul_outcome" "$_ul_start_ms"
}

# Record what a content-changing step upgraded, for the end-of-run summary.
# Best-effort and never fails the step: extracts `version = "X"` → `version = "Y"`
# deltas from changed *.nix / *.toml files, and the set of flake.lock inputs whose
# locked revision moved. Falls back to the bare step name when it cannot
# characterize the change. Called BEFORE `nix fmt` so reformatting can't hide the
# version lines. Each `|| true` guards against the caller's `set -e`/pipefail
# (e.g. `diff` exits 1 on differing inputs, which is the normal case here).
_ul_record_upgrade() {
  local step_name="$1"
  local detail="" olds="" news="" nix_diff=""

  # Package version-string bumps (covers `nix-update -F` and hand-pinned packages).
  # --no-ext-diff/--no-textconv/--no-color force git's built-in unified diff so this
  # parses `-`/`+` lines regardless of the repo's configured diff driver (e.g.
  # difftastic emits columnar structural output that has no `-`/`+` lines).
  nix_diff=$(git diff --no-ext-diff --no-textconv --no-color HEAD -- '*.nix' '*.toml' 2>/dev/null) || true
  if [[ -n $nix_diff ]]; then
    olds=$(printf '%s\n' "$nix_diff" | sed -nE 's/^-[[:space:]]*version = "([^"]+)".*/\1/p' | paste -sd, - 2>/dev/null) || true
    news=$(printf '%s\n' "$nix_diff" | sed -nE 's/^\+[[:space:]]*version = "([^"]+)".*/\1/p' | paste -sd, - 2>/dev/null) || true
    if [[ -n $news ]]; then
      if [[ -n $olds ]]; then detail="${olds} → ${news}"; else detail="$news"; fi
    fi
  fi

  # flake.lock input bumps: name the inputs whose locked rev/narHash changed.
  if ! git diff --quiet HEAD -- flake.lock 2>/dev/null; then
    local inputs=""
    if command -v jq >/dev/null 2>&1; then
      local before="" after=""
      before=$(git show HEAD:flake.lock 2>/dev/null) || true
      after=$(cat flake.lock 2>/dev/null) || true
      inputs=$(
        diff \
          <(printf '%s' "${before:-{\}}" | jq -r '(.nodes // {}) | to_entries[] | "\(.key)=\(.value.locked.rev // .value.locked.narHash // "")"' 2>/dev/null | sort) \
          <(printf '%s' "${after:-{\}}" | jq -r '(.nodes // {}) | to_entries[] | "\(.key)=\(.value.locked.rev // .value.locked.narHash // "")"' 2>/dev/null | sort) \
          2>/dev/null | sed -nE 's/^> ([^=]+)=.*/\1/p' | sort -u | paste -sd, - 2>/dev/null
      ) || true
    fi
    if [[ -n $inputs ]]; then
      if [[ -n $detail ]]; then detail="${detail}; inputs: ${inputs}"; else detail="inputs: ${inputs}"; fi
    elif [[ -z $detail ]]; then
      detail="flake.lock updated"
    fi
  fi

  _UL_UPGRADED_STEPS+=("$step_name")
  if [[ -n $detail ]]; then
    _UL_UPGRADE_NOTES+=("${step_name}: ${detail}")
  else
    _UL_UPGRADE_NOTES+=("$step_name")
  fi
  return 0
}

# Commit a successful step: format content if any changed, write the stamp,
# and commit everything in one commit (content + stamp, or stamp-only on a
# no-op success). On fmt/commit failure: roll back, record failure, return 1.
_ul_commit_updated() {
  local step_name="$1" commit_msg="$2"
  if ! git diff --quiet || ! git diff --cached --quiet; then
    _ul_record_upgrade "$step_name"
    if ! ul_nix fmt; then
      echo "  ✗ Step '${step_name}' nix fmt failed"
      git reset --hard HEAD 2>/dev/null || true
      git clean -fd 2>/dev/null || true
      _UL_STEPS_FAILED=$((_UL_STEPS_FAILED + 1))
      _UL_FAILED_STEPS+=("$step_name")
      return 1
    fi
  fi
  # See ANCHOR ul_run_step-pre-commit-refresh: if THIS step's own uncommitted
  # changes touched flake.lock, the hook bundle ul_setup checked at the start
  # of the run is now stale relative to it. Refresh before the commit below
  # fires git hooks against that bundle (bd pg2-vayo4).
  if ! git diff --quiet -- flake.lock 2>/dev/null || ! git diff --cached --quiet -- flake.lock 2>/dev/null; then
    _ul_ensure_pre_commit_hooks
  fi
  ul_write_stamp "$step_name"
  if ! git add -A || ! git commit -m "$commit_msg" >/dev/null; then
    echo "  ✗ Step '${step_name}' commit failed"
    git reset --hard HEAD 2>/dev/null || true
    git clean -fd 2>/dev/null || true
    _UL_STEPS_FAILED=$((_UL_STEPS_FAILED + 1))
    _UL_FAILED_STEPS+=("$step_name")
    return 1
  fi
  return 0
}

# Commit only the step's stamp (used after a deferral rolled back content).
_ul_commit_stamp_only() {
  local step_name="$1"
  ul_write_stamp "$step_name"
  if ! git add -- "$_UL_STAMP_DIR/$step_name" ||
    ! git commit -m "update-locks: ${step_name} attempted, no update applied" >/dev/null; then
    echo "  ✗ Step '${step_name}' stamp commit failed"
    git reset --hard HEAD 2>/dev/null || true
    git clean -fd 2>/dev/null || true
    _UL_STEPS_FAILED=$((_UL_STEPS_FAILED + 1))
    _UL_FAILED_STEPS+=("$step_name")
    return 1
  fi
  return 0
}

# Print why the brew-lock-update step must be skipped, or nothing when it should
# run. See ANCHOR ul_brew_lock_update.
_ul_brew_lock_skip_reason() {
  if [[ ${UL_CI_MODE:-false} == "true" ]]; then
    echo "UL_CI_MODE is set (CI has no Homebrew)"
  elif ! command -v "${UL_BREW_BIN:-brew}" >/dev/null 2>&1; then
    echo "brew not found (${UL_BREW_BIN:-brew})"
  elif ! command -v "${UL_BREW_LOCK_BIN:-brew-lock}" >/dev/null 2>&1; then
    echo "brew-lock not found (${UL_BREW_LOCK_BIN:-brew-lock})"
  fi
}

# The step command: catalog refresh, then lock regeneration. Run it through
# ul_brew_lock_update_step (which owns the skip decision), not bare.
# ANCHOR: ul_brew_lock_update. The ONLY brew call here is `brew update`.
ul_brew_lock_update() {
  local lock="${UL_BREW_LOCK_FILE:-}" declared="${UL_BREW_DECLARED_FILE:-}"
  local brew_bin="${UL_BREW_BIN:-brew}" lock_bin="${UL_BREW_LOCK_BIN:-brew-lock}"
  local name
  local -a gen=()

  if [[ -z $lock || -z $declared ]]; then
    echo "error: ul_brew_lock_update needs UL_BREW_LOCK_FILE and UL_BREW_DECLARED_FILE" >&2
    return 2
  fi
  if [[ ! -r $declared ]]; then
    echo "error: UL_BREW_DECLARED_FILE is not readable: ${declared}" >&2
    return 2
  fi

  gen=("$lock_bin" generate --brew "$brew_bin" --lock "$lock" --declared "$declared")
  for name in ${UL_BREW_ALLOW_NO_CHECK:-}; do
    gen+=(--allow-no-check "$name")
  done

  "$brew_bin" update
  "${gen[@]}"
}

# Step wrapper: skip (return 0, no stamp, no commit) when brew-lock-update cannot or
# must not run here, otherwise run it under ul_run_step. Optional $1 overrides the
# commit message.
ul_brew_lock_update_step() {
  local msg="${1:-update-locks: refresh Homebrew lock}"
  local reason
  reason="$(_ul_brew_lock_skip_reason)"
  if [[ -n $reason ]]; then
    echo "==> brew-lock-update: skipped: ${reason}"
    # Skipped before ul_run_step, but still a registered step: keep its stamp.
    _UL_REGISTERED_STEPS+=("brew-lock-update")
    _UL_STEPS_SKIPPED=$((_UL_STEPS_SKIPPED + 1))
    # Guarded: a consumer's stand-in copies only the brew functions out of this
    # lib, so the helper may be absent (ANCHOR ul_run_step-step-result-line).
    declare -F _ul_emit_step_result >/dev/null &&
      _ul_emit_step_result "brew-lock-update" skipped "$(_ul_now_ms)"
    return 0
  fi
  ul_run_step "brew-lock-update" "$msg" ul_brew_lock_update
}

# Prune stamps under .update-locks/steps/ whose step was not registered in this
# run (registered = every name passed to ul_run_step, including steps skipped by
# a fresh stamp, plus brew-lock-update skipped in its wrapper).
#
# Decision record: pruning is wanted (orphans accumulate and were removed by
# hand); nothing in the library matches caches by anything but the exact step
# name, so a removed step's stamp can never be consulted again. The run is
# PARTIAL, and prunes NOTHING, when ul_finalize is reached with any failed step
# (_UL_STEPS_FAILED > 0), or when no step was registered (nothing to compare
# against). A resource abort, a signal or a FATAL exit never reach ul_finalize,
# and the library has no step-subset selector. The deletion follows the
# library's own stamp handling (stamps are git-tracked and committed per step,
# and ul_setup demands a clean tree next run), so it is committed as one
# commit; the summary names each removed stamp.
_ul_prune_stale_stamps() {
  _UL_PRUNED_STAMPS=()
  [[ ${_UL_STEPS_FAILED} -eq 0 && ${#_UL_REGISTERED_STEPS[@]} -gt 0 ]] || return 0
  [[ -d $_UL_STAMP_DIR ]] || return 0
  local f name known r
  for f in "$_UL_STAMP_DIR"/*; do
    [[ -f $f ]] || continue
    name="${f##*/}"
    known=0
    for r in "${_UL_REGISTERED_STEPS[@]}"; do
      if [[ $r == "$name" ]]; then
        known=1
        break
      fi
    done
    [[ $known -eq 1 ]] || _UL_PRUNED_STAMPS+=("$name")
  done
  [[ ${#_UL_PRUNED_STAMPS[@]} -gt 0 ]] || return 0
  for name in "${_UL_PRUNED_STAMPS[@]}"; do
    git rm -q -f --ignore-unmatch -- "$_UL_STAMP_DIR/$name" >/dev/null 2>&1 || true
    rm -f -- "$_UL_STAMP_DIR/$name"
  done
  if ! git diff --cached --quiet; then
    if ! git commit -q -m "update-locks: prune stamps of unregistered steps" >/dev/null 2>&1; then
      echo "  ✗ stamp prune commit failed; restoring"
      git reset -q --hard HEAD 2>/dev/null || true
      _UL_PRUNED_STAMPS=()
    fi
  fi
  return 0
}

ul_finalize() {
  _ul_prune_stale_stamps
  echo ""
  echo "=== Update Summary ==="
  echo "  Ran:     ${_UL_STEPS_RAN}"
  echo "  Passed:  ${_UL_STEPS_SUCCEEDED}"
  echo "  Upgraded: ${#_UL_UPGRADED_STEPS[@]}"
  echo "  Deferred: ${_UL_STEPS_DEFERRED}"
  echo "  Transient: ${_UL_STEPS_TRANSIENT}"
  echo "  Failed:  ${_UL_STEPS_FAILED}"
  echo "  Skipped: ${_UL_STEPS_SKIPPED}"

  # Machine-readable result line for the bash↔Go boundary (ADR 0020). pn runs
  # update-locks.sh and, on the green path, sees only exit 0 — it has NO view of
  # the transient count, so a step misclassified transient every run silently
  # skips a real update while keeping `pn workspace update` green. pn parses the
  # LAST "UL_RESULT transient=<N>" line from this script's captured stdout and
  # warns when N>0. Emitted here (before BOTH the failure `exit 1` and the
  # success `exit 0` below) so the count always crosses the boundary; a resource
  # abort exits from ul_run_step earlier and never reaches this line (pn stops
  # the whole run on that exit anyway). Stable key=value form, extensible later.
  echo "UL_RESULT transient=${_UL_STEPS_TRANSIENT}"

  if [[ ${#_UL_PRUNED_STAMPS[@]} -gt 0 ]]; then
    echo ""
    echo "Pruned stamps of unregistered steps:"
    local pruned
    for pruned in "${_UL_PRUNED_STAMPS[@]}"; do
      echo "  - ${pruned}"
    done
  fi

  if [[ ${#_UL_UPGRADED_STEPS[@]} -gt 0 ]]; then
    echo ""
    echo "Upgrades applied:"
    local note
    for note in "${_UL_UPGRADE_NOTES[@]}"; do
      echo "  ⬆ ${note}"
    done
  fi

  if [[ ${_UL_STEPS_FAILED} -gt 0 ]]; then
    echo ""
    echo "Failed steps:"
    for step in "${_UL_FAILED_STEPS[@]}"; do
      echo "  ✗ ${step}"
    done
    exit 1
  fi

  echo ""
  if [[ ${#_UL_UPGRADED_STEPS[@]} -eq 0 ]]; then
    echo "✓ All steps completed successfully — no upgrades (everything already current)."
  else
    echo "✓ All steps completed successfully (${#_UL_UPGRADED_STEPS[@]} upgrade(s) applied)!"
  fi
  exit 0
}
