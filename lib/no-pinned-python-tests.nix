# Fixture tests for lib/no-pinned-python.nix. They run the REAL scan (real
# ripgrep) over small fixture trees: the clean tree passes, each negative
# control fails with the expected message. Wired into `checks`.
{ pkgs }:
let
  npp = import ./no-pinned-python.nix { inherit pkgs; };
  fx = ./fixtures/no-pinned-python;
  scan = "${npp.scan}/bin/no-pinned-python-scan";
in
pkgs.runCommand "no-pinned-python-tests" { } ''
  expect_fail() { # <needle> <scan args...>
    needle="$1"; shift
    if output=$(${scan} "$@" 2>&1); then
      echo "FAIL: scan unexpectedly passed: $*" >&2; exit 1
    fi
    case "$output" in
      *"$needle"*) ;;
      *) echo "FAIL: expected '$needle' in output of: $*" >&2; echo "$output" >&2; exit 1 ;;
    esac
  }

  # clean fixture passes (a commented-out python311 and a lower-bound-only requires-python)
  ${scan} ${fx}/clean

  # negative controls: each pin shape is reported
  for needle in 'pinned.nix:1:' 'overrides.nix' 'Dockerfile:1:' 'pyproject.toml:2:'; do
    expect_fail "$needle" ${fx}/bad
  done

  # an allowlisted file passes; the same tree without the allowlist fails
  ${scan} ${fx}/allowlisted ${fx}/allowlisted/allowlist.txt
  expect_fail 'pinned.nix' ${fx}/allowlisted

  # allowlist validation: tracker id, too-short reason, stale entry
  expect_fail 'issue-tracker id' ${fx}/bad-allowlist ${fx}/bad-allowlist/allowlist.txt
  expect_fail 'does not exist' ${fx}/bad-allowlist ${fx}/bad-allowlist/stale.txt

  touch $out
''
