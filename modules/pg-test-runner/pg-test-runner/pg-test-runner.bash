# shellcheck shell=bash
# pg-test-runner core library — data-driven discovery + execution engine.
# See docs/superpowers/specs/2026-08-24-pg-test-runner-design.md (rev 6),
# section 2, for the normative behavior this file implements.
#
# Every function here is a plain function operating on globals populated by
# ptr_run (or, in unit tests, by the test itself) — there is no object model,
# just a small set of arrays/strings threaded through. jq does all JSON
# reading; bash never hand-parses JSON.
#
# Engine-internal tool resolution (jq, timeout) is DELIBERATELY separate from
# the language `tools` gate (section 2.5): these two vars resolve via an
# ABSOLUTE nix store path when the assembled wrapper injects them (config
# injection, see default.nix), falling back to a bare PATH lookup for raw
# source / test runs. This is NOT the same mechanism as the `tools` list
# check below, which MUST see only the ambient PATH so a missing language
# tool fails loudly rather than being silently satisfied by pg-test-runner's
# own bundled fallback.
#
# Default here for a direct-library unit test, which sources this file and
# calls its functions WITHOUT ever loading pg-test-runner.sh (so no config
# injection could apply anyway). The REAL resolution -- reading
# PG_TEST_RUNNER_JQ_BIN/PG_TEST_RUNNER_TIMEOUT_BIN -- deliberately lives in
# pg-test-runner.sh, not here: mkBashScript composes the assembled script as
# `libraries -> support .bash (sourced) -> config lines -> .sh body
# (INLINED, not sourced)`, so a config-injected var is genuinely unreadable
# from this file at the point it is sourced. Worse, a read placed in a
# FUNCTION here would still be textually inside a followed `source`, which
# is exactly the shape shellcheck's unused-variable analysis fails to
# recognize as a use of the config line -- so the assembled artifact's own
# lint pass caught this twice (first as a file-scope ordering bug, then
# again as a same shape hiding inside a function) before the read was moved
# to the one place shellcheck treats as the same textual unit as the config
# lines: the inlined .sh body.
PTR_JQ="jq"
PTR_TIMEOUT="timeout"

ptr_err() {
  printf 'pg-test-runner: %s\n' "$1" >&2
}

ptr_die() {
  # $1: exit code, $2: message
  ptr_err "$2"
  exit "$1"
}

# ---------------------------------------------------------------------------
# Config loading + validation (section 2.1, 2.6 exit 13)
# ---------------------------------------------------------------------------

# Validate the config at $1: readable, valid JSON, version == 1, and every
# argv template uses only the closed placeholder set (section 2.1). Exits 13
# on any failure; MUST be called before any project discovery/execution so
# the check happens at "startup" regardless of which languages get used.
ptr_validate_config() {
  local path="$1"
  [[ -n $path && -r $path ]] || ptr_die 13 "config not found or unreadable: '$path'"
  "$PTR_JQ" empty "$path" >/dev/null 2>&1 || ptr_die 13 "config is not valid JSON: $path"

  local version
  version="$("$PTR_JQ" -r '.version // empty' "$path" 2>/dev/null)"
  [[ $version == "1" ]] || ptr_die 13 "config has unsupported version '$version' (expected 1): $path"

  # projectTimeouts (optional): object of <project path suffix> -> positive
  # integer seconds. A malformed override must fail loudly at startup, never
  # silently fall back to (or worse, disable) the cap.
  "$PTR_JQ" -e '
      (.projectTimeouts // {}) as $o |
      ($o | type) == "object" and
      all($o | to_entries[]; (.key | test("^[^/].*[^/]$|^[^/]$")) and (.value | type) == "number" and .value > 0 and .value == (.value | floor))
    ' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config projectTimeouts must map project path suffixes (no leading/trailing '/') to positive integer seconds: $path"

  # projectExtraPaths (optional, bead pg2-41fzsf): object of <project path
  # suffix> -> array of non-empty glob patterns relative to the project root
  # (no leading '/'). Extra paths count as test inputs in --files mode.
  "$PTR_JQ" -e '
      (.projectExtraPaths // {}) as $o |
      ($o | type) == "object" and
      all($o | to_entries[]; (.key | test("^[^/].*[^/]$|^[^/]$")) and
        (.value | type) == "array" and
        all(.value[]; type == "string" and length > 0 and (startswith("/") | not)))
    ' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config projectExtraPaths must map project path suffixes (no leading/trailing '/') to arrays of non-empty relative glob patterns: $path"

  # projectInputs (optional): same shape as projectExtraPaths. A project a key
  # matches runs in --files mode only when a changed file matches one of the
  # globs, whatever its language (the opt-in for a language without `inputs`).
  "$PTR_JQ" -e '
      (.projectInputs // {}) as $o |
      ($o | type) == "object" and
      all($o | to_entries[]; (.key | test("^[^/].*[^/]$|^[^/]$")) and
        (.value | type) == "array" and
        all(.value[]; type == "string" and length > 0 and (startswith("/") | not)))
    ' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config projectInputs must map project path suffixes (no leading/trailing '/') to arrays of non-empty relative glob patterns: $path"

  # languages[].inputs (optional, bead pg2-41fzsf): which changed files make
  # --files mode run a project. names: basename globs; dirs: directory names
  # (single path components); goEmbed: also count files named by a //go:embed
  # directive. A language without `inputs` runs on ANY changed file.
  "$PTR_JQ" -e '
      all(.languages[]?; (.inputs // {}) as $i |
        ($i | type) == "object" and
        (($i.names // []) | type == "array" and all(.[]; type == "string" and length > 0)) and
        (($i.dirs // []) | type == "array" and all(.[]; type == "string" and length > 0 and (contains("/") | not))) and
        (($i.goEmbed // false) | type == "boolean") and
        (($i.goPackages // false) | type == "boolean"))
    ' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config languages[].inputs must be an object with names/dirs string arrays (dirs without '/') and boolean goEmbed/goPackages: $path"

  # Run limits (optional, bead pg2-r9ly8): maxConcurrentRuns and
  # slotWaitSeconds are non-negative integers, niceLevel an integer 0..19. A
  # malformed value must fail loudly, never silently disable the policy.
  "$PTR_JQ" -e '
      def nonneg_int: type == "number" and . >= 0 and . == floor;
      (.maxConcurrentRuns // 0 | nonneg_int) and
      (.slotWaitSeconds // 0 | nonneg_int) and
      (.niceLevel // 0 | nonneg_int and . <= 19)
    ' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config maxConcurrentRuns/slotWaitSeconds must be non-negative integers and niceLevel an integer 0-19: $path"

  # projectConcurrency (optional, bead pg2-nnf7z): how many projects ONE
  # pg-test-runner process runs at the same time; a positive integer.
  "$PTR_JQ" -e '(.projectConcurrency // 1) | type == "number" and . >= 1 and . == floor' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config projectConcurrency must be a positive integer: $path"

  # languages[].env (optional): object of environment variable name -> string
  # value, set on that language's test process only. A malformed block must
  # fail loudly, never silently run unthrottled.
  "$PTR_JQ" -e '
      all(.languages[]?; (.env // {}) as $e |
        ($e | type) == "object" and
        all($e | to_entries[]; (.key | test("^[A-Za-z_][A-Za-z0-9_]*$")) and (.value | type) == "string"))
    ' "$path" >/dev/null 2>&1 ||
    ptr_die 13 "config languages[].env must be an object mapping variable names to string values: $path"

  local known=(jobs labels label unitExclusion allLabels race)
  local tokens
  tokens="$("$PTR_JQ" -r '
      [ .languages[]? |
        (.run.unit // []), (.run.labels // []), (.run.all // []),
        (.run.probe.unit // []), (.run.probe.labels // []), (.run.probe.all // [])
      ] | flatten | .[]?
    ' "$path" 2>/dev/null)"

  local line placeholder ok k
  while IFS= read -r line; do
    [[ -z $line ]] && continue
    while [[ $line =~ \{([a-zA-Z]+)\} ]]; do
      placeholder="${BASH_REMATCH[1]}"
      ok=0
      for k in "${known[@]}"; do
        [[ $k == "$placeholder" ]] && ok=1 && break
      done
      [[ $ok == 1 ]] || ptr_die 13 "config uses unknown placeholder '{$placeholder}' in an argv template"
      line="${line/\{"$placeholder"\}/}"
    done
  done <<<"$tokens"
}

# ---------------------------------------------------------------------------
# Path utilities
# ---------------------------------------------------------------------------

# Lexically normalize $1 to an absolute path (relative to $PWD if not already
# absolute). Purely string-based: never resolves symlinks and never requires
# the path to exist, so it works for a deleted file's path string (section
# 2.3, --files mode) and for the "nonexistent path" usage-error check.
ptr_abspath() {
  local input="$1" path
  if [[ $input == /* ]]; then
    path="$input"
  else
    path="$PWD/$input"
  fi

  local -a parts out
  parts=()
  out=()
  IFS='/' read -ra parts <<<"$path"
  local p n
  for p in "${parts[@]}"; do
    case "$p" in
    "" | ".") continue ;;
    "..")
      n=${#out[@]}
      if ((n > 0)); then
        out=("${out[@]:0:n-1}")
      fi
      ;;
    *) out+=("$p") ;;
    esac
  done

  if ((${#out[@]} == 0)); then
    printf '/'
  else
    local joined
    joined="$(
      IFS=/
      echo "${out[*]}"
    )"
    printf '/%s' "$joined"
  fi
}

# $1: root (absolute, normalized), $2: path (absolute, normalized, under root
# or equal to it). Prints the path relative to root ("" when path == root).
ptr_relpath() {
  local root="$1" dir="$2"
  if [[ $dir == "$root" ]]; then
    printf ''
  elif [[ $root == "/" ]]; then
    printf '%s' "${dir#/}"
  elif [[ $dir == "$root"/* ]]; then
    printf '%s' "${dir#"$root"/}"
  else
    printf '%s' "$dir"
  fi
}

# The repo TOPLEVEL: the nearest ancestor of $1 containing a `.git` entry
# (file or directory — a linked worktree's .git is a file), found by a plain
# upward walk with no git invocation (section 2.3). $1 need not exist.
# Prints the toplevel path and returns 0, or prints nothing and returns 1.
ptr_find_toplevel() {
  local dir="$1"
  while [[ ! -d $dir && $dir != "/" ]]; do
    dir="$(dirname "$dir")"
  done
  while true; do
    if [[ -e "$dir/.git" ]]; then
      printf '%s' "$dir"
      return 0
    fi
    [[ $dir == "/" ]] && return 1
    dir="$(dirname "$dir")"
  done
}

# ---------------------------------------------------------------------------
# Ignore matching (section 2.3: gitignore-style, both directions, subtree
# pruning — an ignored directory AND everything below it is pruned).
# ---------------------------------------------------------------------------

# Global: IGNORE_PATTERNS (array), populated by the caller from config.

# A single path segment (an ancestor prefix, relative to the ignore root)
# matches a pattern if: the pattern contains an internal slash (anchored —
# match the FULL relative path exactly), or it does not (match the BASENAME
# at any depth).
ptr_segment_matches_ignore() {
  local seg="$1" pat base
  for pat in "${IGNORE_PATTERNS[@]}"; do
    base="${pat%/}"
    if [[ $base == */* ]]; then
      [[ $seg == "$base" ]] && return 0
    else
      [[ ${seg##*/} == "$base" ]] && return 0
    fi
  done
  return 1
}

# $1: a path relative to the ignore root ("" for the root itself, never
# ignored). Ignored if $1 OR ANY ancestor prefix of $1 matches a pattern —
# this is what makes an ignored directory's descendants stay pruned even when
# their own basename doesn't match anything (e.g. a go.mod several levels
# under a `fixtures/` directory).
ptr_is_ignored() {
  local relpath="$1"
  [[ -z $relpath ]] && return 1

  local -a parts
  IFS='/' read -ra parts <<<"$relpath"
  local prefix="" part
  for part in "${parts[@]}"; do
    [[ -z $part ]] && continue
    if [[ -z $prefix ]]; then
      prefix="$part"
    else
      prefix="$prefix/$part"
    fi
    ptr_segment_matches_ignore "$prefix" && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# Language registry (cached from config; section 2.1 `languages[]`)
# ---------------------------------------------------------------------------

# Globals populated: LANG_NAME[] (parallel to) LANG_JSON[] (compact JSON of
# that language's full config entry). Order preserved from the config file.
ptr_load_languages() {
  LANG_NAME=()
  LANG_JSON=()
  local count i
  count="$("$PTR_JQ" -r '.languages | length' "$PTR_CONFIG")"
  for ((i = 0; i < count; i++)); do
    LANG_NAME+=("$("$PTR_JQ" -r ".languages[$i].name" "$PTR_CONFIG")")
    LANG_JSON+=("$("$PTR_JQ" -c ".languages[$i]" "$PTR_CONFIG")")
  done
}

ptr_lang_json() {
  local name="$1" i
  for i in "${!LANG_NAME[@]}"; do
    if [[ ${LANG_NAME[$i]} == "$name" ]]; then
      printf '%s' "${LANG_JSON[$i]}"
      return 0
    fi
  done
  return 1
}

# Prints the name of every configured language whose markers glob-match
# inside directory $1, in configuration order. A directory matching several
# languages' markers yields several lines — deliberately: all of them run
# (section 2.3).
ptr_languages_matching_dir() {
  local dir="$1" i
  for i in "${!LANG_NAME[@]}"; do
    local -a markers
    mapfile -t markers < <("$PTR_JQ" -r '.markers[]?' <<<"${LANG_JSON[$i]}")
    local m matched=0
    for m in "${markers[@]}"; do
      if compgen -G "$dir/$m" >/dev/null 2>&1; then
        matched=1
        break
      fi
    done
    [[ $matched == 1 ]] && printf '%s\n' "${LANG_NAME[$i]}"
  done
}

# ---------------------------------------------------------------------------
# Discovery (section 2.3)
# ---------------------------------------------------------------------------

# Prints candidate directories nearest-first, walking up from $1 to $2
# (ceiling). $3 ("1"/"0"): whether the ceiling itself is a candidate.
ptr_upward_candidates() {
  local dir="$1" ceiling="$2" include_ceiling="$3"
  while true; do
    if [[ $dir == "$ceiling" ]]; then
      [[ $include_ceiling == 1 ]] && printf '%s\n' "$dir"
      return 0
    fi
    printf '%s\n' "$dir"
    [[ $dir == "/" ]] && return 0
    dir="$(dirname "$dir")"
  done
}

# Walks the candidates from ptr_upward_candidates, skipping ignored ones
# (continuing the walk PAST them — section 2.3), and stops at the nearest
# candidate that matches ANY language's markers, printing "path\tlang" for
# every matching language there. Prints nothing (and returns 1) if no
# candidate matches.
ptr_upward_resolve() {
  local start_dir="$1" ceiling="$2" include_ceiling="$3" relroot="$4"
  local cand rel
  while IFS= read -r cand; do
    [[ -z $cand ]] && continue
    rel="$(ptr_relpath "$relroot" "$cand")"
    ptr_is_ignored "$rel" && continue

    local -a langs
    mapfile -t langs < <(ptr_languages_matching_dir "$cand")
    if ((${#langs[@]} > 0)); then
      local l
      for l in "${langs[@]}"; do
        printf '%s\t%s\n' "$cand" "$l"
      done
      return 0
    fi
  done <<<"$(ptr_upward_candidates "$start_dir" "$ceiling" "$include_ceiling")"
  return 1
}

# Downward scan rooted at $1, relative to $2 for ignore matching. Prunes
# ignored subtrees in BOTH senses (never a project root, never descended
# into) and never follows symlinks. Does NOT stop at a discovered project
# root — real nesting requires descent (section 2.3).
ptr_downward_scan() {
  local dir="$1" root="$2"
  local rel
  rel="$(ptr_relpath "$root" "$dir")"
  ptr_is_ignored "$rel" && return 0

  local -a langs
  mapfile -t langs < <(ptr_languages_matching_dir "$dir")
  local l
  for l in "${langs[@]}"; do
    printf '%s\t%s\n' "$dir" "$l"
  done

  local entry
  while IFS= read -r -d '' entry; do
    ptr_downward_scan "$entry" "$root"
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
}

# ---------------------------------------------------------------------------
# Mode resolvers. Each prints deduped-or-not "path\tlang" lines to stdout and
# MAY call ptr_die (exit 2 / exit 12) on a fatal resolution failure. Callers
# MUST invoke these via a plain `var="$(fn ...)"` (never a `<(...)` process
# substitution) so a die's exit code is observable as the assignment's exit
# status (section 2.6).
# ---------------------------------------------------------------------------

# --files mode prints "path<TAB>lang<TAB>flag<TAB>scope" per (changed file,
# project) pair, flag 1 when that file counts as a test input of the project and
# 0 when it does not. scope is "ALL" (whole project), a project-relative package
# directory (languages with inputs.goPackages), or empty (flag 0, or a language
# without goPackages, which also means whole project). ptr_run keeps the projects with at least one flag-1 file
# and reports the others as skipped.
ptr_resolve_files_mode() {
  local toplevel
  toplevel="$(ptr_find_toplevel "$PWD")" || true
  if [[ -z $toplevel ]]; then
    ptr_die 2 "--files requires running inside a repository (no .git ancestor found from $PWD)"
  fi

  # Caches shared with the ptr_* helpers below through dynamic scope.
  local -A PTR_INPUTS_CACHE=() PTR_EXTRA_CACHE=() PTR_PINPUT_CACHE=() PTR_EMBED_CACHE=()
  local f abs dir matches line mpath mlang flag scope rules
  for f in "$@"; do
    abs="$(ptr_abspath "$f")"
    dir="$(dirname "$abs")"
    matches="$(ptr_upward_resolve "$dir" "$toplevel" 1 "$toplevel")" || true
    [[ -z $matches ]] && continue
    while IFS= read -r line; do
      [[ -z $line ]] && continue
      mpath="${line%%$'\t'*}"
      mlang="${line#*$'\t'}"
      scope=""
      if ptr_file_counts "$abs" "$mpath" "$mlang"; then
        flag=1
        # A language with inputs.goPackages scopes the run to the packages the
        # file touches; "ALL" (or an empty field for any other language) keeps
        # the whole project.
        rules="$(ptr_inputs_rules "$mlang")"
        if [[ $'\n'$rules$'\n' == *$'\nG:1\n'* ]]; then scope="$(ptr_go_scope "$abs" "$mpath" "$mlang")"; fi
      else
        flag=0
      fi
      printf '%s\t%s\t%s\t%s\n' "$mpath" "$mlang" "$flag" "$scope"
    done <<<"$matches"
  done
}

# The language's `inputs` rules, one per line ("N:<glob>", "D:<dir>", "E:1"),
# cached per language in PTR_INPUTS_CACHE. Prints nothing for a language with no
# `inputs` (every file counts).
ptr_inputs_rules() {
  local lang="$1"
  if [[ -z ${PTR_INPUTS_CACHE["$lang"]+x} ]]; then
    local lang_json
    lang_json="$(ptr_lang_json "$lang")" || lang_json='{}'
    PTR_INPUTS_CACHE["$lang"]="$("$PTR_JQ" -r '
      if .inputs == null then empty else
        ((.inputs.names // [])[] | "N:" + .),
        ((.inputs.dirs // [])[] | "D:" + .),
        (if .inputs.goEmbed == true then "E:1" else empty end),
        (if .inputs.goPackages == true then "G:1" else empty end),
        "X:1"
      end' <<<"$lang_json")"
  fi
  printf '%s' "${PTR_INPUTS_CACHE["$lang"]}"
}

# Prints the config's projectExtraPaths patterns that apply to project $1 (a key
# equals the path or is a trailing run of its components; every matching key
# contributes), one per line.
ptr_extra_paths_for() {
  local path="$1"
  if [[ -z ${PTR_EXTRA_CACHE["$path"]+x} ]]; then
    PTR_EXTRA_CACHE["$path"]="$("$PTR_JQ" -r --arg p "$path" '
      (.projectExtraPaths // {}) | to_entries[]
      | select(.key as $k | $p == $k or ($p | endswith("/" + $k)))
      | .value[]' "$PTR_CONFIG")"
  fi
  printf '%s' "${PTR_EXTRA_CACHE["$path"]}"
}

# Prints the config's projectInputs patterns that apply to project $1 (same key
# matching as projectExtraPaths), one per line. Empty when no key matches.
ptr_project_inputs_for() {
  local path="$1"
  if [[ -z ${PTR_PINPUT_CACHE["$path"]+x} ]]; then
    PTR_PINPUT_CACHE["$path"]="$("$PTR_JQ" -r --arg p "$path" '
      (.projectInputs // {}) | to_entries[]
      | select(.key as $k | $p == $k or ($p | endswith("/" + $k)))
      | .value[]' "$PTR_CONFIG")"
  fi
  printf '%s' "${PTR_PINPUT_CACHE["$path"]}"
}

# $1: a path relative to some directory, $2: a glob. Succeeds when the path, or
# any leading directory of it, matches the glob (so a pattern naming a directory
# covers everything below it). `*` also crosses `/` here: over-matching only
# makes the runner run a suite it could have skipped, never the reverse.
ptr_path_under_glob() {
  local rel="$1" pat="$2" prefix="" part
  pat="${pat%/}"
  local -a parts
  IFS='/' read -ra parts <<<"$rel"
  for part in "${parts[@]}"; do
    [[ -z $part ]] && continue
    if [[ -z $prefix ]]; then prefix="$part"; else prefix="$prefix/$part"; fi
    # shellcheck disable=SC2053  # the unquoted right-hand side IS the glob
    [[ $prefix == $pat ]] && return 0
  done
  return 1
}

# Scans the project's Go files for //go:embed directives and caches the result in
# PTR_EMBED_CACHE[$1] as "<go file dir>\t<pattern>" lines, or the single word
# UNPARSEABLE when a directive cannot be read with certainty (the caller then
# treats every file as a test input: when in doubt, run the suite).
ptr_scan_embeds() {
  local project="$1"
  [[ -n ${PTR_EMBED_CACHE["$project"]+x} ]] && return 0
  local embeds="" grc=0 gofile text rest tok pat bad=0 any
  # A temp file, not a command substitution: the output holds NUL separators
  # (--null), which a substitution would drop.
  local hits_file
  if ! hits_file="$(mktemp "${PG_TEST_RUNNER_TMP_ROOT:-/tmp}/pg-test-runner-embeds.XXXXXX" 2>/dev/null)"; then
    PTR_EMBED_CACHE["$project"]="UNPARSEABLE"
    return 0
  fi
  grep -rEH --null --include='*.go' \
    --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=.worktrees --exclude-dir=.direnv \
    '^[[:space:]]*//go:embed([[:space:]]|$)' "$project" >"$hits_file" 2>/dev/null || grc=$?
  if ((grc > 1)); then
    rm -f "$hits_file"
    PTR_EMBED_CACHE["$project"]="UNPARSEABLE"
    return 0
  fi
  while IFS= read -r -d '' gofile && IFS= read -r text; do
    rest="${text#*//go:embed}"
    any=0
    while :; do
      rest="${rest#"${rest%%[![:space:]]*}"}"
      [[ -z $rest ]] && break
      case "$rest" in
      \"*)
        rest="${rest#\"}"
        if [[ $rest != *\"* ]]; then
          bad=1
          break
        fi
        tok="${rest%%\"*}"
        rest="${rest#*\"}"
        [[ $tok == *\\* ]] && {
          bad=1
          break
        }
        ;;
      \`*)
        rest="${rest#\`}"
        if [[ $rest != *\`* ]]; then
          bad=1
          break
        fi
        tok="${rest%%\`*}"
        rest="${rest#*\`}"
        ;;
      *)
        tok="${rest%%[[:space:]]*}"
        rest="${rest#"$tok"}"
        ;;
      esac
      pat="${tok#all:}"
      if [[ -z $pat || $pat == /* || $pat == *..* ]]; then
        bad=1
        break
      fi
      embeds+="$(dirname "$gofile")"$'\t'"$pat"$'\n'
      any=1
    done
    if ((bad == 1 || any == 0)); then
      rm -f "$hits_file"
      PTR_EMBED_CACHE["$project"]="UNPARSEABLE"
      return 0
    fi
  done <"$hits_file"
  rm -f "$hits_file"
  PTR_EMBED_CACHE["$project"]="$embeds"
}

# $1: absolute changed file, $2: project directory, $3: language. Succeeds when the
# file counts as a test input of the project (so the suite must run). A language
# without `inputs` counts every file. Otherwise a file counts when its basename
# matches `inputs.names`, a directory component of it is in `inputs.dirs`, it
# matches the project's projectExtraPaths, or (with `inputs.goEmbed`) a
# //go:embed directive in the project names it. A file the rules cannot place
# (outside the project, unreadable embed directive) counts: when in doubt, run.
ptr_file_counts() {
  local file="$1" project="$2" lang="$3"
  local rules
  rules="$(ptr_inputs_rules "$lang")"

  local rel
  # A project with projectInputs counts only the files those globs match.
  local pinputs
  pinputs="$(ptr_project_inputs_for "$project")"
  if [[ -n $pinputs ]]; then
    rel="$(ptr_relpath "$project" "$file")"
    [[ $rel == "$file" ]] && return 0
    local ppat
    while IFS= read -r ppat; do
      [[ -z $ppat ]] && continue
      ptr_path_under_glob "$rel" "$ppat" && return 0
    done <<<"$pinputs"
    return 1
  fi
  [[ -z $rules ]] && return 0

  rel="$(ptr_relpath "$project" "$file")"
  [[ $rel == "$file" ]] && return 0
  local base="${rel##*/}" reldir="" rule kind val embed=0
  [[ $rel == */* ]] && reldir="${rel%/*}"
  local -a comps=()
  IFS='/' read -ra comps <<<"$reldir"
  local c
  while IFS= read -r rule; do
    kind="${rule%%:*}"
    val="${rule#*:}"
    case "$kind" in
    N)
      # shellcheck disable=SC2053  # the unquoted right-hand side IS the glob
      [[ $base == $val ]] && return 0
      ;;
    D)
      for c in "${comps[@]}"; do
        [[ $c == "$val" ]] && return 0
      done
      ;;
    E) embed=1 ;;
    esac
  done <<<"$rules"

  local pat
  while IFS= read -r pat; do
    [[ -z $pat ]] && continue
    ptr_path_under_glob "$rel" "$pat" && return 0
  done <<<"$(ptr_extra_paths_for "$project")"

  if ((embed == 1)); then
    ptr_scan_embeds "$project"
    local scanned="${PTR_EMBED_CACHE["$project"]}"
    [[ $scanned == "UNPARSEABLE" ]] && return 0
    local gdir epat sub
    while IFS=$'\t' read -r gdir epat; do
      [[ -z $gdir ]] && continue
      [[ $file == "$gdir"/* ]] || continue
      sub="${file#"$gdir"/}"
      ptr_path_under_glob "$sub" "$epat" && return 0
    done <<<"$scanned"
  fi
  return 1
}

# $1: absolute changed file, $2: project directory, $3: language. For a flag-1
# file of a language with inputs.goPackages, prints the project-relative
# directory of the package it touches, or "ALL" when it can only select the
# whole project (module and workspace files, vendor/, an embedded or declared
# extra file, anything the rules cannot place). A printed directory that holds
# no Go package is widened to the whole project later (ptr_go_expand_scope), so
# a deleted directory keeps the old behavior.
ptr_go_scope() {
  local file="$1" project="$2" lang="$3" rel base reldir="" rule c
  rel="$(ptr_relpath "$project" "$file")"
  if [[ $rel == "$file" ]]; then
    printf 'ALL'
    return 0
  fi
  base="${rel##*/}"
  [[ $rel == */* ]] && reldir="${rel%/*}"
  case "$base" in
  go.mod | go.sum | go.work | go.work.sum)
    printf 'ALL'
    return 0
    ;;
  esac
  local -a comps=()
  IFS='/' read -ra comps <<<"$reldir"
  local pkgdir="" seen_testdata=0
  for c in "${comps[@]}"; do
    if [[ $c == vendor ]]; then
      printf 'ALL'
      return 0
    fi
    if [[ $c == testdata && $seen_testdata == 0 ]]; then
      seen_testdata=1
      continue
    fi
    ((seen_testdata == 1)) || pkgdir="${pkgdir:+$pkgdir/}$c"
  done
  if ((seen_testdata == 1)); then
    printf '%s' "${pkgdir:-.}"
    return 0
  fi
  if [[ $base == *.go ]]; then
    printf '%s' "${reldir:-.}"
    return 0
  fi
  # Other names rules (cgo/assembly sources): the package they sit in.
  while IFS= read -r rule; do
    [[ ${rule%%:*} == N ]] || continue
    # shellcheck disable=SC2053  # the unquoted right-hand side IS the glob
    if [[ $base == ${rule#*:} ]]; then
      printf '%s' "${reldir:-.}"
      return 0
    fi
  done <<<"$(ptr_inputs_rules "$lang")"
  printf 'ALL'
}

# $1: project directory, $2: newline-separated project-relative package
# directories that hold changed files. Prints, one per line, the `go test`
# package arguments for those packages plus every package of the same module
# that imports one of them, directly or transitively (imports, test imports and
# external-test imports all count, so the set errs large). Prints nothing, which
# means "run the whole project", when go list fails, a directory holds no
# package, or the selection is every package. Never smaller than the touched
# packages plus their importers.
ptr_go_expand_scope() {
  local project="$1" dirs="$2" listing=""
  # `go list` can fail transiently on a loaded host; a failure here widens the
  # run to the whole project, so retry before giving up. A real failure
  # (broken module) fails every attempt and still falls back.
  for _ in 1 2 3; do
    if listing="$(cd "$project" && "$PTR_TIMEOUT" 120 go list -e -f \
      $'{{.ImportPath}}\t{{with .Module}}{{.Dir}}{{end}}\t{{.Dir}}\t{{join .Imports " "}} {{join .TestImports " "}} {{join .XTestImports " "}}' \
      ./... 2>/dev/null)" && [[ -n $listing ]]; then
      break
    fi
    listing=""
  done
  [[ -z $listing ]] && return 0

  local -A dir_to_pkg=() imports=() selected=()
  local -a pkgs=()
  local ip moddir pdir imps rel
  while IFS=$'\t' read -r ip moddir pdir imps; do
    [[ -z $ip || -z $moddir ]] && return 0
    if [[ $pdir == "$moddir" ]]; then rel="."; else rel="${pdir#"$moddir"/}"; fi
    dir_to_pkg["$rel"]="$ip"
    imports["$ip"]="$imps"
    pkgs+=("$ip")
  done <<<"$listing"

  local d
  while IFS= read -r d; do
    [[ -z $d ]] && continue
    [[ -n ${dir_to_pkg["$d"]:-} ]] || return 0
    selected["${dir_to_pkg["$d"]}"]=1
  done <<<"$dirs"

  local changed=1 imp
  while ((changed == 1)); do
    changed=0
    for ip in "${pkgs[@]}"; do
      [[ -n ${selected["$ip"]:-} ]] && continue
      for imp in ${imports["$ip"]}; do
        if [[ -n ${selected["$imp"]:-} ]]; then
          selected["$ip"]=1
          changed=1
          break
        fi
      done
    done
  done

  ((${#selected[@]} >= ${#pkgs[@]})) && return 0
  for rel in "${!dir_to_pkg[@]}"; do
    [[ -n ${selected["${dir_to_pkg["$rel"]}"]:-} ]] || continue
    if [[ $rel == "." ]]; then printf '.\n'; else printf './%s\n' "$rel"; fi
  done | sort
}

ptr_resolve_paths_mode() {
  local input
  for input in "$@"; do
    local abs
    abs="$(ptr_abspath "$input")"
    if [[ ! -e $abs ]]; then
      ptr_die 2 "no such file or directory: $input"
    fi

    local start_dir
    if [[ -f $abs ]]; then
      start_dir="$(dirname "$abs")"
    else
      start_dir="$abs"
    fi

    local toplevel
    toplevel="$(ptr_find_toplevel "$start_dir")" || true

    local ceiling include_ceiling relroot
    if [[ -n $toplevel ]]; then
      relroot="$toplevel"
      if [[ $abs == "$toplevel" ]]; then
        ceiling="$toplevel"
        include_ceiling=1
      else
        # The toplevel is an up-walk candidate ONLY when the original path IS
        # the toplevel (section 2.3) — otherwise exclude it so a query below
        # a self-marked toplevel reaches the downward-scan fallback instead
        # of vacuously matching the root.
        ceiling="$toplevel"
        include_ceiling=0
      fi
    else
      relroot="/"
      ceiling="/"
      include_ceiling=1
    fi

    local matches
    matches="$(ptr_upward_resolve "$start_dir" "$ceiling" "$include_ceiling" "$relroot")" || true
    if [[ -n $matches ]]; then
      printf '%s\n' "$matches"
      continue
    fi

    local scan_relroot
    if [[ -n $toplevel ]]; then
      scan_relroot="$toplevel"
    else
      scan_relroot="$start_dir"
    fi
    matches="$(ptr_downward_scan "$start_dir" "$scan_relroot")" || true
    if [[ -n $matches ]]; then
      printf '%s\n' "$matches"
      continue
    fi

    ptr_die 12 "no project found for path (upward or downward): $input"
  done
}

ptr_resolve_all_mode() {
  local toplevel
  toplevel="$(ptr_find_toplevel "$PWD")" || true
  if [[ -z $toplevel ]]; then
    ptr_die 2 "--all requires running inside a repository (no .git ancestor found from $PWD)"
  fi
  ptr_downward_scan "$toplevel" "$toplevel"
}

# ---------------------------------------------------------------------------
# Placeholder substitution + per-project execution (sections 2.1, 2.4, 2.6)
# ---------------------------------------------------------------------------

ptr_cpu_count() {
  if command -v nproc >/dev/null 2>&1; then
    nproc
    return
  fi
  if command -v getconf >/dev/null 2>&1 && getconf _NPROCESSORS_ONLN >/dev/null 2>&1; then
    getconf _NPROCESSORS_ONLN
    return
  fi
  if command -v sysctl >/dev/null 2>&1 && sysctl -n hw.ncpu >/dev/null 2>&1; then
    sysctl -n hw.ncpu
    return
  fi
  printf '4'
}

# $1: the configured `jobs` value (string). "0" resolves to the CPU count.
ptr_jobs_value() {
  local configured="$1"
  if [[ $configured == "0" ]]; then
    ptr_cpu_count
  else
    printf '%s' "$configured"
  fi
}

# $1: this language's JSON, $2: a raw requested label. Applies labelAliases
# then labelPrefix (section 2.1).
ptr_map_label() {
  local lang_json="$1" label="$2" prefix alias
  prefix="$("$PTR_JQ" -r '.labelPrefix // ""' <<<"$lang_json")"
  alias="$("$PTR_JQ" -r --arg l "$label" '.labelAliases[$l] // $l' <<<"$lang_json")"
  printf '%s%s' "$prefix" "$alias"
}

# $1: this language's labelPrefix (may be empty). Uses the GLOBAL
# NON_UNIT_LABELS_JSON (the config's top-level nonUnitLabels, set once by the
# caller) — never a hardcoded string (section 2.1/2.4).
ptr_unit_exclusion() {
  local prefix="$1"
  "$PTR_JQ" -r --arg p "$prefix" 'map("!" + $p + .) | join(",")' <<<"$NON_UNIT_LABELS_JSON"
}

ptr_all_labels() {
  "$PTR_JQ" -r 'join(",")' <<<"$NON_UNIT_LABELS_JSON"
}

# Substring-level substitution of the five closed placeholders within one
# argv token (section 2.1).
ptr_render_token() {
  local token="$1" jobs_val="$2" labels_joined="$3" label_val="$4" unit_excl="$5" all_labels="$6"
  token="${token//\{jobs\}/$jobs_val}"
  token="${token//\{labels\}/$labels_joined}"
  token="${token//\{label\}/$label_val}"
  token="${token//\{unitExclusion\}/$unit_excl}"
  token="${token//\{allLabels\}/$all_labels}"
  printf '%s' "$token"
}

# ---------------------------------------------------------------------------
# Host-wide run slots + niceness (bead pg2-r9ly8)
# ---------------------------------------------------------------------------
# Many agent sessions share one machine, and each commit-time / pre-land hook
# run can start a `go test ./...` (with -race for a direct run) that by itself wants every core. Observed
# 2026-10-07: 2-5 such runs at once plus nix builds pushed the 1m load average
# to 50-150 on 11 cores. Two policies bound that, both configurable:
#
#   maxConcurrentRuns  at most N project invocations run at once ACROSS ALL
#                      pg-test-runner processes on the host (0 = unlimited);
#   niceLevel          each invocation runs under `nice -n <level>` so
#                      interactive work and daemons keep the CPU.
#
# The semaphore is a set of symlinks `slot.1 .. slot.N` under a lock root that
# every caller shares regardless of its own TMPDIR. `ln -s` is atomic and
# fails when the name exists, so creating the link IS taking the slot; the link
# target records the owner as "<pid>:<process start time>". A slot is STALE
# (reclaimable) when that pid is dead or now belongs to a process with a
# different start time (pid recycling). Reclaiming is best-effort: the cap is a
# SOFT bound, and in the worst case a reclaim race lets one extra run through.
# The slot wait is bounded (slotWaitSeconds) and FAILS OPEN: a runner that
# cannot get a slot in time runs anyway, with a warning, rather than blocking a
# commit or pre-land gate indefinitely.

# Directory holding the slot links. Per-user so another account's stale files
# can never wedge this one.
ptr_slot_root() {
  printf '%s' "${PG_TEST_RUNNER_LOCK_ROOT:-/tmp/pg-test-runner-slots.$(id -u)}"
}

# $1: pid. Prints that process's start time, whitespace-normalised; empty and
# non-zero when the process does not exist.
ptr_proc_stamp() {
  local out
  out="$(ps -o lstart= -p "$1" 2>/dev/null)" || return 1
  [[ -n $out ]] || return 1
  tr -s ' ' <<<"$out"
}

# $1: a slot link's recorded owner ("<pid>:<start time>"). Succeeds when that
# exact process is still alive.
ptr_slot_owner_alive() {
  local owner="$1" pid stamp now
  pid="${owner%%:*}"
  stamp="${owner#*:}"
  [[ $pid =~ ^[0-9]+$ ]] || return 1
  now="$(ptr_proc_stamp "$pid")" || return 1
  [[ $now == "$stamp" ]]
}

# $1: max slots (>= 1), $2: seconds to wait for one (0 = try once). On
# success sets PTR_SLOT_HELD to the slot's path and returns 0; returns 1 when
# none became free within the wait budget (or the lock root is unusable).
ptr_slot_acquire() {
  local max="$1" wait_secs="$2" root owner k link target aside deadline stamp
  root="$(ptr_slot_root)"
  mkdir -p "$root" 2>/dev/null || return 1
  stamp="$(ptr_proc_stamp "$$")" || return 1
  owner="$$:$stamp"
  deadline=$((SECONDS + wait_secs))
  while :; do
    for ((k = 1; k <= max; k++)); do
      link="$root/slot.$k"
      if ln -s "$owner" "$link" 2>/dev/null; then
        PTR_SLOT_HELD="$link"
        return 0
      fi
      target="$(readlink "$link" 2>/dev/null)" || continue
      if ! ptr_slot_owner_alive "$target"; then
        # Stale: move it aside first (rename is atomic, so only one reclaimer
        # wins), re-check what we actually moved, then try to take the slot.
        aside="$root/.reclaim.$$.$k"
        if mv "$link" "$aside" 2>/dev/null; then
          if ptr_slot_owner_alive "$(readlink "$aside" 2>/dev/null)"; then
            # Lost a race: we moved a live owner's fresh link. Put it back.
            # (BSD `mv -n` exits 0 without moving when the target exists, so
            # always sweep the leftover aside link afterwards.)
            mv -n "$aside" "$link" 2>/dev/null
            rm -f "$aside"
            continue
          fi
          rm -f "$aside"
          if ln -s "$owner" "$link" 2>/dev/null; then
            PTR_SLOT_HELD="$link"
            return 0
          fi
        fi
      fi
    done
    ((SECONDS >= deadline)) && return 1
    sleep 1
  done
}

# Releases the slot named by PTR_SLOT_HELD, but only if it is still OURS (a
# reclaimer may have taken it if we were wrongly judged dead).
ptr_slot_release() {
  local link="${PTR_SLOT_HELD:-}" target stamp
  [[ -n $link ]] || return 0
  target="$(readlink "$link" 2>/dev/null)" || return 0
  stamp="$(ptr_proc_stamp "$$")" || stamp=""
  [[ $target == "$$:$stamp" ]] && rm -f "$link"
  PTR_SLOT_HELD=""
  return 0
}

# Resolves the run limits into MAX_CONCURRENT_RUNS, NICE_LEVEL and
# SLOT_WAIT_SECONDS: environment override, else config key, else default
# (no cap, no niceness, 600s wait). Needs PTR_CONFIG. The environment wins so
# an operator can disable or tune the policy for one run without editing the
# nix-generated config; a bad override is a usage error (exit 2).
ptr_load_limits() {
  local pair var env_name key default val
  for pair in \
    "MAX_CONCURRENT_RUNS:PG_TEST_RUNNER_MAX_CONCURRENT_RUNS:maxConcurrentRuns:0" \
    "NICE_LEVEL:PG_TEST_RUNNER_NICE_LEVEL:niceLevel:0" \
    "SLOT_WAIT_SECONDS:PG_TEST_RUNNER_SLOT_WAIT_SECONDS:slotWaitSeconds:600" \
    "PROJECT_CONCURRENCY:PG_TEST_RUNNER_PROJECT_CONCURRENCY:projectConcurrency:1"; do
    IFS=: read -r var env_name key default <<<"$pair"
    val="${!env_name:-}"
    if [[ -n $val ]]; then
      [[ $val =~ ^[0-9]+$ ]] || ptr_die 2 "$env_name must be a non-negative integer, got '$val'"
    else
      val="$("$PTR_JQ" -r --arg k "$key" --arg d "$default" '.[$k] // $d | tostring' "$PTR_CONFIG")"
    fi
    printf -v "$var" '%s' "$val"
  done
  # 0 projects at once makes no sense (the config check rejects it too); an
  # environment override of 0 is a usage error rather than a silent hang.
  ((10#$PROJECT_CONCURRENCY >= 1)) ||
    ptr_die 2 "PG_TEST_RUNNER_PROJECT_CONCURRENCY must be a positive integer, got '$PROJECT_CONCURRENCY'"
}

# Prints the timeout cap (seconds) for project directory $1: the config's
# `projectTimeouts` entry whose key equals the path or is a trailing run of its
# path components (longest key wins), else the global TIMEOUT_SECONDS. A project's
# cap differs from the global one only when an entry names it explicitly.
ptr_timeout_for() {
  local path="$1" overrides='{}'
  overrides="${PROJECT_TIMEOUTS_JSON:-$overrides}"
  "$PTR_JQ" -r --arg p "$path" --arg d "$TIMEOUT_SECONDS" '
    [ to_entries[] | select(.key as $k | $p == $k or ($p | endswith("/" + $k))) ]
    | sort_by(.key | length) | (last // {value: $d}) | .value | tostring
  ' <<<"$overrides"
}

# Prints where project $1's cap comes from: the matching `projectTimeouts` key
# (same selection as ptr_timeout_for), else `global`.
ptr_timeout_source_for() {
  local path="$1" overrides='{}'
  overrides="${PROJECT_TIMEOUTS_JSON:-$overrides}"
  "$PTR_JQ" -r --arg p "$path" '
    [ to_entries[] | select(.key as $k | $p == $k or ($p | endswith("/" + $k))) ]
    | sort_by(.key | length) | (last // {key: "global"}) | .key
  ' <<<"$overrides"
}

# Runs one argv template (JSON array, already placeholder-substituted values
# supplied) in $1 (project root), bounded by ptr_timeout_for. Returns the
# underlying tool's exit status; a `timeout` expiry (124) is reported as a
# failure naming the project and the cap (section 2.1/2.6).
ptr_invoke() {
  local path="$1" run_template="$2" jobs_val="$3" labels_joined="$4" label_val="$5" unit_excl="$6" all_labels="$7"
  local -a raw_tokens cmd
  mapfile -t raw_tokens < <("$PTR_JQ" -r '.[]' <<<"$run_template")
  cmd=()
  local tok
  for tok in "${raw_tokens[@]}"; do
    # {race}: a whole-token placeholder for the Go race detector flag. It renders
    # as `-race` unless PG_TEST_RUNNER_RACE=0, in which case the token is
    # dropped (not left empty). The hook wrapper sets it to 0 at every stage;
    # an unset value keeps the race detector on, the historical behaviour.
    if [[ $tok == "{race}" ]]; then
      if [[ ${PG_TEST_RUNNER_RACE:-1} != "0" ]]; then cmd+=("-race"); fi
      continue
    fi
    # Package scope (--files mode, languages with inputs.goPackages): the
    # whole-token `./...` becomes the selected packages. PTR_RUN_PKGS is set by
    # ptr_execute_one (dynamic scope); empty or unset keeps `./...`.
    if [[ $tok == "./..." && -n ${PTR_RUN_PKGS[*]:-} ]]; then
      cmd+=("${PTR_RUN_PKGS[@]}")
      continue
    fi
    cmd+=("$(ptr_render_token "$tok" "$jobs_val" "$labels_joined" "$label_val" "$unit_excl" "$all_labels")")
  done

  # Host-wide run slot (see "Host-wide run slots" above). Taken BEFORE the
  # timeout starts, so time spent queued never counts against the project's
  # cap, and before the private TMPDIR exists so a queued run holds no
  # temp dir while it waits. Unset limits (a direct library test) mean no cap and no niceness.
  local -a nice_prefix=() env_prefix=()
  # Per-language run environment (config languages[].env), passed down from
  # ptr_execute_one through PTR_RUN_ENV_JSON (a JSON object, "" when none).
  if [[ -n ${PTR_RUN_ENV_JSON:-} ]]; then
    local -a env_pairs
    mapfile -t env_pairs < <("$PTR_JQ" -r 'to_entries[] | "\(.key)=\(.value)"' <<<"$PTR_RUN_ENV_JSON")
    if [[ ${#env_pairs[@]} -gt 0 ]]; then env_prefix=(env "${env_pairs[@]}"); fi
  fi
  local slot_wait="${SLOT_WAIT_SECONDS:-600}" have_slot=0
  if [[ ${NICE_LEVEL:-0} -gt 0 ]] && command -v nice >/dev/null 2>&1; then
    nice_prefix=(nice -n "$NICE_LEVEL")
  fi
  if [[ ${MAX_CONCURRENT_RUNS:-0} -gt 0 ]]; then
    if ptr_slot_acquire "$MAX_CONCURRENT_RUNS" "$slot_wait"; then
      have_slot=1
    elif [[ -n ${PG_TEST_RUNNER_TRANSIENT_FILE:-} ]]; then
      # A caller that asked to be told about transient stops (pg-hooks run
      # pre-land) gets no fail-open run: the slot wait ending is reported as
      # transient, and the project is not run. Other callers are unchanged.
      # The line is TAB separated: token, path, waited seconds, maxConcurrentRuns.
      ptr_err "no run slot free after ${slot_wait}s (maxConcurrentRuns=$MAX_CONCURRENT_RUNS); not running $path (transient: runner-no-slot)"
      printf 'runner-no-slot\t%s\t%s\t%s\n' "$path" "$slot_wait" "$MAX_CONCURRENT_RUNS" >>"$PG_TEST_RUNNER_TRANSIENT_FILE" 2>/dev/null || true
      return 75
    else
      ptr_err "warning: no run slot free after ${slot_wait}s (maxConcurrentRuns=$MAX_CONCURRENT_RUNS); running $path without one"
    fi
  fi

  # Each invocation gets a FRESH, EMPTY TMPDIR under a bounded parent
  # ($PG_TEST_RUNNER_TMP_ROOT, default /tmp), never the caller's. Tools such as
  # `go test` hash every file/directory a test opens for their result cache; a
  # long-lived session $TMPDIR (tens of thousands of entries, GBs) turned a ~90s
  # run into a >300s timeout (bead pg2-c9j66). The caller's TMPDIR is
  # deliberately NOT inherited; the dir is removed afterwards on success,
  # failure and `timeout` expiry alike. If it cannot be created we warn and
  # fall back to the inherited environment rather than refusing to run.
  local status tmp_root tmp_dir="" timeout_secs
  timeout_secs="$(ptr_timeout_for "$path")"
  tmp_root="${PG_TEST_RUNNER_TMP_ROOT:-/tmp}"
  if ! tmp_dir="$(mktemp -d "${tmp_root%/}/pg-test-runner.XXXXXX" 2>/dev/null)"; then
    tmp_dir=""
    ptr_err "warning: cannot create a private TMPDIR under $tmp_root; running $path with the inherited TMPDIR"
  fi

  if [[ -n $tmp_dir ]]; then
    (cd "$path" && TMPDIR="$tmp_dir" "$PTR_TIMEOUT" "$timeout_secs" "${nice_prefix[@]}" "${env_prefix[@]}" "${cmd[@]}")
    status=$?
    rm -rf "$tmp_dir"
  else
    (cd "$path" && "$PTR_TIMEOUT" "$timeout_secs" "${nice_prefix[@]}" "${env_prefix[@]}" "${cmd[@]}")
    status=$?
  fi
  if [[ $have_slot == 1 ]]; then ptr_slot_release; fi
  if [[ $status -eq 124 ]]; then
    ptr_err "project $path timed out after ${timeout_secs}s cap"
    if [[ -n ${PG_TEST_RUNNER_TRANSIENT_FILE:-} ]]; then
      # TAB separated: token, path, cap seconds, cap source (global or key).
      printf 'runner-cap\t%s\t%s\t%s\n' "$path" "$timeout_secs" "$(ptr_timeout_source_for "$path")" >>"$PG_TEST_RUNNER_TRANSIENT_FILE" 2>/dev/null || true
    fi
  fi
  return "$status"
}

# Executes one discovered (path, language) pair for the requested label
# selection. Prints one summary line (section 2.7) and returns 0 (ok/skip),
# 10 (failure), or 11 (tool missing) — never any other code, matching the
# execution-phase precedence in section 2.6.
ptr_execute_one() {
  local path="$1" lang="$2" labels_csv="$3"
  local lang_json
  lang_json="$(ptr_lang_json "$lang")" || ptr_die 13 "internal error: unknown language '$lang'"

  local -a tools
  mapfile -t tools < <("$PTR_JQ" -r '.tools[]?' <<<"$lang_json")
  local t
  for t in "${tools[@]}"; do
    if ! command -v "$t" >/dev/null 2>&1; then
      printf '[SKIP] %s (%s) required tool missing from PATH: %s — add it to the relevant home-manager profile\n' "$path" "$lang" "$t"
      return 11
    fi
  done

  local mode_key
  case "$labels_csv" in
  unit) mode_key="unit" ;;
  all) mode_key="all" ;;
  *) mode_key="labels" ;;
  esac

  local probe
  probe="$("$PTR_JQ" -c --arg k "$mode_key" '.run.probe[$k] // empty' <<<"$lang_json")"
  if [[ -n $probe && $probe != "null" ]]; then
    local -a probe_argv
    mapfile -t probe_argv < <("$PTR_JQ" -r '.[]' <<<"$probe")
    if ! (cd "$path" && "${probe_argv[@]}") >/dev/null 2>&1; then
      if [[ ${PTR_MODE:-} == "paths" ]]; then
        printf '[SKIP] %s (%s) probe vacuous for %s selection\n' "$path" "$lang" "$mode_key"
      fi
      return 0
    fi
  fi

  local run_template
  run_template="$("$PTR_JQ" -c --arg k "$mode_key" '.run[$k] // empty' <<<"$lang_json")"
  if [[ -z $run_template || $run_template == "null" ]]; then
    ptr_die 13 "language '$lang' has no run.$mode_key template configured"
  fi

  # Read by ptr_invoke (bash dynamic scope); empty when the language has no env.
  local PTR_RUN_ENV_JSON
  PTR_RUN_ENV_JSON="$("$PTR_JQ" -c 'if (.env // {}) == {} then empty else .env end' <<<"$lang_json")"

  local label_prefix jobs_val unit_excl all_labels
  label_prefix="$("$PTR_JQ" -r '.labelPrefix // ""' <<<"$lang_json")"
  jobs_val="$(ptr_jobs_value "$JOBS_CONFIGURED")"
  unit_excl="$(ptr_unit_exclusion "$label_prefix")"
  all_labels="$(ptr_all_labels)"

  # Package scope for --files mode (see ptr_go_expand_scope); only the unit
  # selection is scoped, since build tags change the import graph.
  local -a PTR_RUN_PKGS=()
  local scope_dirs="${PTR_SCOPE_DIRS["$path"$'\t'"$lang"]:-}"
  if [[ $mode_key == "unit" && -n $scope_dirs ]]; then
    mapfile -t PTR_RUN_PKGS < <(ptr_go_expand_scope "$path" "$scope_dirs")
    if [[ -n ${PTR_RUN_PKGS[*]:-} ]]; then
      printf '[SCOPE] %s (%s) %s package(s) touched or importing a touched package: %s\n' "$path" "$lang" "${#PTR_RUN_PKGS[@]}" "${PTR_RUN_PKGS[*]}"
    fi
  fi

  local has_label_placeholder=0
  if "$PTR_JQ" -e 'any(.[]; test("\\{label\\}"))' <<<"$run_template" >/dev/null 2>&1; then
    has_label_placeholder=1
  fi

  local -a labels_list
  labels_list=()
  if [[ $mode_key == "labels" ]]; then
    IFS=',' read -ra labels_list <<<"$labels_csv"
  fi

  local start_time end_time duration overall_ok=1
  start_time=$(date +%s)

  if [[ $mode_key == "labels" && $has_label_placeholder == 1 ]]; then
    local raw_label mapped_label
    for raw_label in "${labels_list[@]}"; do
      mapped_label="$(ptr_map_label "$lang_json" "$raw_label")"
      if ! ptr_invoke "$path" "$run_template" "$jobs_val" "" "$mapped_label" "$unit_excl" "$all_labels"; then
        overall_ok=0
      fi
    done
  else
    local labels_joined=""
    if [[ $mode_key == "labels" ]]; then
      local -a mapped
      mapped=()
      local rl
      for rl in "${labels_list[@]}"; do
        mapped+=("$(ptr_map_label "$lang_json" "$rl")")
      done
      labels_joined="$(
        IFS=,
        echo "${mapped[*]}"
      )"
    fi
    if ! ptr_invoke "$path" "$run_template" "$jobs_val" "$labels_joined" "" "$unit_excl" "$all_labels"; then
      overall_ok=0
    fi
  fi

  end_time=$(date +%s)
  duration=$((end_time - start_time))

  if [[ $overall_ok == 1 ]]; then
    printf '[PASS] %s (%s) %ss\n' "$path" "$lang" "$duration"
    return 0
  else
    printf '[FAIL] %s (%s) %ss\n' "$path" "$lang" "$duration"
    return 10
  fi
}

# $1: labels csv, remaining args: "path\tlang" project entries. Runs every
# project, prints one summary line each, and returns the aggregate exit code
# per section 2.6's execution-phase precedence: 10 > 11 > 0.
#
# With PROJECT_CONCURRENCY > 1 (bead pg2-nnf7z) up to that many projects run at
# the same time, each in a background subshell whose combined output goes to a
# private file; the files are replayed in discovery order once every project
# finished, so output never interleaves and the summary stays deterministic. The
# host-wide slot cap (maxConcurrentRuns) still bounds the real parallelism: a
# project beyond the cap just queues in ptr_slot_acquire. The default is 1
# (serial), the historical behaviour.
ptr_execute_projects() {
  local labels_csv="$1"
  shift
  local -a projects
  projects=("$@")

  ((${#projects[@]} == 0)) && return 0

  local any_failed=0 any_tool_missing=0
  local entry path lang rc

  local width=$((10#${PROJECT_CONCURRENCY:-1}))
  local outdir=""
  if ((width > 1 && ${#projects[@]} > 1)); then
    if ! outdir="$(mktemp -d "${PG_TEST_RUNNER_TMP_ROOT:-/tmp}/pg-test-runner-out.XXXXXX" 2>/dev/null)"; then
      outdir=""
      ptr_err "warning: cannot create an output dir under ${PG_TEST_RUNNER_TMP_ROOT:-/tmp}; running projects one at a time"
    fi
  fi

  if [[ -n $outdir ]]; then
    local i=0 running=0 other_rc=0
    for entry in "${projects[@]}"; do
      while ((running >= width)); do
        wait -n || true
        running=$((running - 1))
      done
      path="${entry%%$'\t'*}"
      lang="${entry#*$'\t'}"
      (
        # The EXIT trap records the status however the subshell ends: a plain
        # return, a failing command under set -e, or ptr_die's `exit`.
        trap 'echo $? >"$outdir/'"$i"'.rc"' EXIT
        ptr_execute_one "$path" "$lang" "$labels_csv" >"$outdir/$i.out" 2>&1
      ) &
      running=$((running + 1))
      i=$((i + 1))
    done
    wait || true
    for ((i = 0; i < ${#projects[@]}; i++)); do
      cat "$outdir/$i.out" 2>/dev/null || true
      rc=$(cat "$outdir/$i.rc" 2>/dev/null) || rc=1
      case "$rc" in
      0) ;;
      10) any_failed=1 ;;
      11) any_tool_missing=1 ;;
      *) ((other_rc != 0)) || other_rc=$rc ;;
      esac
    done
    rm -rf "$outdir"
    # An error other than a test failure (for example a bad config, which
    # ptr_die reports with its own code) wins, as it does in the serial path
    # where ptr_die exits the whole run on the spot.
    ((other_rc == 0)) || return "$other_rc"
    if [[ $any_failed == 1 ]]; then
      return 10
    elif [[ $any_tool_missing == 1 ]]; then
      return 11
    fi
    return 0
  fi

  for entry in "${projects[@]}"; do
    path="${entry%%$'\t'*}"
    lang="${entry#*$'\t'}"
    # Guarded (&&/||), NOT a plain statement: under the injected `set -e`, an
    # unguarded failing call here would abort the WHOLE run after the first
    # failing project instead of continuing across the remaining ones
    # (section 2.6: "the run continues across projects").
    rc=0
    ptr_execute_one "$path" "$lang" "$labels_csv" && rc=0 || rc=$?
    case "$rc" in
    10) any_failed=1 ;;
    11) any_tool_missing=1 ;;
    esac
  done

  if [[ $any_failed == 1 ]]; then
    return 10
  elif [[ $any_tool_missing == 1 ]]; then
    return 11
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Top-level entry point, called by pg-test-runner.sh after argument parsing.
# ---------------------------------------------------------------------------

# $1: mode (files|paths|all), $2: labels csv, $3: config path, remaining: the
# mode's own arguments (files or paths; empty for `all`).
ptr_run() {
  local mode="$1" labels_csv="$2" config_path="$3"
  shift 3

  ptr_validate_config "$config_path"
  PTR_CONFIG="$config_path"
  PTR_MODE="$mode"
  ptr_load_languages
  mapfile -t IGNORE_PATTERNS < <("$PTR_JQ" -r '.ignore[]?' "$PTR_CONFIG")
  NON_UNIT_LABELS_JSON="$("$PTR_JQ" -c '.nonUnitLabels // []' "$PTR_CONFIG")"
  TIMEOUT_SECONDS="$("$PTR_JQ" -r '.timeoutSeconds' "$PTR_CONFIG")"
  PROJECT_TIMEOUTS_JSON="$("$PTR_JQ" -c '.projectTimeouts // {}' "$PTR_CONFIG")"
  JOBS_CONFIGURED="$("$PTR_JQ" -r '.jobs' "$PTR_CONFIG")"
  ptr_load_limits

  # Guarded so the exit-code check below always runs — matters when ptr_run is
  # exercised directly (e.g. a lib-level bats test) without the assembled
  # script's injected `set -e`, where an unguarded failing assignment would
  # otherwise just fall through with a stale $?.
  local raw resolve_rc=0
  case "$mode" in
  files) raw="$(ptr_resolve_files_mode "$@")" && resolve_rc=0 || resolve_rc=$? ;;
  paths) raw="$(ptr_resolve_paths_mode "$@")" && resolve_rc=0 || resolve_rc=$? ;;
  all) raw="$(ptr_resolve_all_mode)" && resolve_rc=0 || resolve_rc=$? ;;
  *) ptr_die 2 "internal error: unknown mode '$mode'" ;;
  esac
  if [[ $resolve_rc -ne 0 ]]; then
    exit "$resolve_rc"
  fi

  local -A seen
  seen=()
  # project "<path>\t<lang>" -> newline-separated package dirs (--files mode,
  # inputs.goPackages); absent means the whole project. Read by ptr_execute_one
  # through dynamic scope.
  local -A PTR_SCOPE_DIRS
  PTR_SCOPE_DIRS=()
  local -a projects
  projects=()
  local line
  if [[ $mode == "files" ]]; then
    # Lines are "path<TAB>lang<TAB>flag" (see ptr_resolve_files_mode). A project
    # runs when at least one changed file counts as a test input; otherwise it is
    # skipped, and one line says so (bead pg2-41fzsf).
    local -A counted nfiles scope_whole
    local -a order
    counted=()
    scope_whole=()
    nfiles=()
    order=()
    local key flag fpath flang scope
    while IFS= read -r line; do
      [[ -z $line ]] && continue
      IFS=$'\t' read -r fpath flang flag scope <<<"$line"
      key="$fpath"$'\t'"$flang"
      if [[ -z ${seen["$key"]:-} ]]; then
        seen["$key"]=1
        order+=("$key")
        counted["$key"]=0
        nfiles["$key"]=0
      fi
      nfiles["$key"]=$((nfiles["$key"] + 1))
      if [[ $flag == 1 ]]; then
        counted["$key"]=1
        if [[ -z $scope || $scope == ALL ]]; then
          scope_whole["$key"]=1
        elif [[ -z ${scope_whole["$key"]:-} ]]; then
          case $'\n'"${PTR_SCOPE_DIRS["$key"]:-}"$'\n' in
          *$'\n'"$scope"$'\n'*) ;;
          *) PTR_SCOPE_DIRS["$key"]="${PTR_SCOPE_DIRS["$key"]:+${PTR_SCOPE_DIRS["$key"]}$'\n'}$scope" ;;
          esac
        fi
      fi
    done <<<"$raw"
    for key in "${!scope_whole[@]}"; do unset 'PTR_SCOPE_DIRS[$key]'; done
    for key in "${order[@]}"; do
      if [[ ${counted["$key"]} == 1 ]]; then
        projects+=("$key")
      else
        printf '[SKIP] %s (%s) none of the %s changed file(s) under it is a test input (source, module file, testdata, embedded or declared extra path); suite not run\n' \
          "${key%%$'\t'*}" "${key#*$'\t'}" "${nfiles["$key"]}"
      fi
    done
  else
    while IFS= read -r line; do
      [[ -z $line ]] && continue
      if [[ -z ${seen["$line"]:-} ]]; then
        seen["$line"]=1
        projects+=("$line")
      fi
    done <<<"$raw"
  fi

  local final_rc=0
  ptr_execute_projects "$labels_csv" "${projects[@]}" && final_rc=0 || final_rc=$?
  exit "$final_rc"
}
