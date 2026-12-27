# Pinned-Python drift guard: a cheap ripgrep text scan that fails when a source
# tree pins a non-default Python interpreter. Built only as a flake
# `checks.<system>` attribute (CI or an explicit `nix build`); it MUST NOT be
# wired into the pre-commit hook bundle or into an eval-time assertion, so it
# adds nothing to `pn workspace update`.
#
# Flagged in `*.nix`, `Dockerfile*` and `pyproject.toml` (a line whose first
# non-blank character is `#` is a comment and is ignored):
#   - python3<digits> and python3<digits>Packages (a pinned minor version)
#   - packageOverrides and overridePythonAttrs
#   - `FROM python:3...` base images
#   - a `requires-python` upper bound (a `<` in the specifier)
#
# Allowlist file (optional): one entry per line, `<path> : <reason>`, where
# <path> is relative to the scanned tree and exempts that whole file. Blank lines
# and lines starting with `#` are ignored. The reason MUST be words (at least
# three), MUST NOT be an issue-tracker id, and an entry naming a file that does
# not exist fails the check so the list cannot rot.
{ pkgs }:
let
  scan = pkgs.writeShellApplication {
    name = "no-pinned-python-scan";
    runtimeInputs = [
      pkgs.ripgrep
      pkgs.gawk
      pkgs.coreutils
    ];
    text = ''
      # usage: no-pinned-python-scan <src> [allowlist]
      src="$1"
      allowlist="''${2:-}"
      fail=0

      declare -A allowed=()
      if [ -n "$allowlist" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in ""|\#*) continue ;; esac
          path="''${line%% : *}"
          reason="''${line#* : }"
          if [ "$path" = "$line" ] || [ -z "$path" ]; then
            echo "FAIL: allowlist entry has no ' : <reason>' part: $line" >&2
            fail=1
            continue
          fi
          words=$(printf '%s' "$reason" | wc -w)
          if [ "$words" -lt 3 ]; then
            echo "FAIL: allowlist reason for $path must be at least three words: $reason" >&2
            fail=1
          fi
          if printf '%s' "$reason" | rg -q '\b(tc|pg2|pg)-[a-z0-9]{3,}\b'; then
            echo "FAIL: allowlist reason for $path cites an issue-tracker id; say it in words: $reason" >&2
            fail=1
          fi
          if [ ! -e "$src/$path" ]; then
            echo "FAIL: allowlist entry names a file that does not exist: $path" >&2
            fail=1
          fi
          allowed["$path"]=1
        done < "$allowlist"
      fi

      pattern='python3[0-9]+|packageOverrides|overridePythonAttrs|^\s*FROM\s+python:3|requires-python\s*=\s*"[^"]*<'
      hits=$(cd "$src" && rg --no-heading --line-number --no-ignore --hidden --no-messages \
        -g '*.nix' -g 'Dockerfile*' -g 'pyproject.toml' -e "$pattern" . || true)

      while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        file="''${hit%%:*}"
        file="''${file#./}"
        rest="''${hit#*:}"
        content="''${rest#*:}"
        # a comment-only line is documentation, not a pin
        if printf '%s' "$content" | rg -q '^\s*#'; then continue; fi
        if [ -n "''${allowed[$file]:-}" ]; then continue; fi
        echo "FAIL: pinned Python: $file:$rest" >&2
        fail=1
      done <<< "$hits"

      if [ "$fail" -ne 0 ]; then
        echo "Use the default python3, or add the file to the allowlist with a reason in words." >&2
        exit 1
      fi
      echo "no pinned Python found"
    '';
  };
in
{
  inherit scan;

  # mkCheck { name?; src; allowlist? } -> a derivation that fails on a pinned Python in src.
  mkCheck =
    {
      name ? "no-pinned-python",
      src,
      allowlist ? null,
    }:
    pkgs.runCommand name { } ''
      ${scan}/bin/no-pinned-python-scan ${src} ${if allowlist == null then "" else "${allowlist}"}
      touch $out
    '';
}
