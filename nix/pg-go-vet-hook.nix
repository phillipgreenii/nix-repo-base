# Opt-in pg-go-vet pre-commit / pre-land hook, the sibling of golangci-hook.nix
# (see docs/hooks.md "Linters run at pre-commit" and its HK-2 cross-reference).
# Consumers enable it with
#
#   phillipgreenii.pre-commit.extraHooks = pkgs: {
#     pg-go-vet = inputs.nix-repo-base.lib.mkPgGoVetHook { inherit pkgs; };
#   };
#
# and classify it `check` in their hookKinds (an unclassified hook fails
# evaluation).
#
# Behaviour:
#   - runs only in the Go modules (nearest go.mod above a staged file) that the
#     hook's files touch (the same discovery as golangci-hook.nix);
#   - runs `pg-go-vet ./...` in each touched module and blocks on ANY non-zero
#     exit: findings (1) and usage or load errors (2) alike, since a type or load
#     error is never a pass. There is no new-from-rev mode: a module is made
#     clean before it adopts the hook;
#   - pg-go-vet and the go it was BUILT with come from the hook's store closure
#     with GOTOOLCHAIN=local and GOWORK=off (the checker must run with the same
#     go it was built with; a workspace-mode PATH go is not that), and PATH is
#     reset to that closure plus a C compiler (cgo), coreutils, git, findutils;
#     NO nix is on it (HK-2: a git hook MUST NOT invoke nix);
#   - skips with a notice inside the nix build sandbox (checks.pre-commit has no
#     network and cannot load the package graph); the module's lint derivation
#     with `checkTools = [ pgGoVet ]` still enforces the rule there.
#
# PG_GO_VET_SHOW_PATH=1 prints the reset PATH on stdout and exits (test hook).
{
  pkgs,
  go ? pkgs.go,
  # The checker, built with the same `go` (see pgGoVet in lib/go-builders.nix).
  pg-go-vet ? (import ../lib/go-builders.nix { inherit pkgs; }).pgGoVet,
  # C compiler for packages importing cgo code (nix go defaults to CC=clang and
  # CGO_ENABLED=1); on the reset PATH instead of /usr/bin so nix stays off it.
  cc ? pkgs.stdenv.cc,
}:
let
  script = pkgs.writeShellScript "pg-go-vet-touched-modules" ''
    set -euo pipefail
    export PATH="${
      pkgs.lib.makeBinPath [
        go
        pg-go-vet
        cc
        pkgs.git
        pkgs.coreutils
        pkgs.findutils
      ]
    }"
    if [ -n "''${PG_GO_VET_SHOW_PATH:-}" ]; then
      printf '%s\n' "$PATH"
      exit 0
    fi
    if [ -n "''${IN_NIX_BUILD:-}" ] || [ -n "''${NIX_BUILD_TOP:-}" ]; then
      echo "pg-go-vet hook: inside the nix build sandbox (checks.pre-commit); skipping (the module's lint derivation with checkTools enforces the rule)." >&2
      exit 0
    fi
    export GOTOOLCHAIN=local GOWORK=off

    top="$(git rev-parse --show-toplevel)"
    modules=""
    for f in "$@"; do
      d="$(dirname -- "$f")"
      while :; do
        if [ -f "$top/$d/go.mod" ]; then
          modules="$modules$d"$'\n'
          break
        fi
        [ "$d" = "." ] && break
        d="$(dirname -- "$d")"
      done
    done
    modules="$(printf '%s' "$modules" | sort -u)"

    rc=0
    while IFS= read -r m; do
      [ -n "$m" ] || continue
      echo "pg-go-vet hook: $m" >&2
      (cd "$top/$m" && pg-go-vet ./...) || rc=1
    done <<<"$modules"
    exit "$rc"
  '';
in
{
  enable = true;
  name = "pg-go-vet (scrape-path rule, touched Go modules)";
  entry = "${script}";
  files = "(\\.go$|(^|/)go\\.(mod|sum)$)";
  pass_filenames = true;
  require_serial = true;
}
