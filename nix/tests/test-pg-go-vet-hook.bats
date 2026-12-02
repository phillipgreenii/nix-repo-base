#!/usr/bin/env bats
# The opt-in pg-go-vet hook (nix/pg-go-vet-hook.nix) against the REAL pg-go-vet
# and go in a throwaway git repo with stdlib fixture modules and a local-replace
# stub of github.com/phillipgreenii/x. Env (set by the flake check):
# HOOK (the hook entry) and EXPECTED_GO (the go the tool was built with).

setup() {
  [[ -n "${HOOK-}" ]] || skip "HOOK comes from the flake check pg-go-vet-hook"
  work="$BATS_TEST_TMPDIR"
  export HOME="$work/home" GOCACHE="$work/gocache" GOPATH="$work/gopath"
  export GOFLAGS=-mod=mod GOPROXY=off
  mkdir -p "$HOME"
  unset NIX_BUILD_TOP IN_NIX_BUILD PG_GO_VET_SHOW_PATH
  repo="$work/repo"
  mkdir -p "$repo/stubs/x/scrapesnap/scrapetest"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name t

  # Local-replace stub of the module the checker resolves ScrapeNotBlocked in.
  printf 'module github.com/phillipgreenii/x\n\ngo 1.26\n' >"$repo/stubs/x/go.mod"
  cat >"$repo/stubs/x/scrapesnap/scrapetest/scrapetest.go" <<'GO'
package scrapetest

import (
	"net/http"
	"testing"
)

func ScrapeNotBlocked(t testing.TB, h http.Handler, path string, opts ...any) {}
GO

  for m in good bad; do
    mkdir -p "$repo/$m"
    printf 'module example.com/%s\n\ngo 1.26\n\nrequire github.com/phillipgreenii/x v0.0.0\n\nreplace github.com/phillipgreenii/x => ../stubs/x\n' "$m" >"$repo/$m/go.mod"
  done
  # good: a /metrics root that only reads a snapshot, plus the untagged scrape test.
  cat >"$repo/good/good.go" <<'GO'
package good

import "net/http"

func handler(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte("ok")) }

func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /metrics", handler)
	return m
}
GO
  cat >"$repo/good/scrape_test.go" <<'GO'
package good

import (
	"testing"

	"github.com/phillipgreenii/x/scrapesnap/scrapetest"
)

func TestScrape(t *testing.T) { scrapetest.ScrapeNotBlocked(t, Mux(), "/metrics") }
GO
  # bad: the /metrics handler runs a subprocess.
  cat >"$repo/bad/bad.go" <<'GO'
package bad

import (
	"net/http"
	"os/exec"
)

func handler(w http.ResponseWriter, r *http.Request) {
	out, _ := exec.Command("git", "status").Output()
	_, _ = w.Write(out)
}

func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /metrics", handler)
	return m
}
GO
  git -C "$repo" add -A
  git -C "$repo" commit -q -m base
}

run_hook() {
  cd "$repo" || return 1
  run "$HOOK" "$@"
}

@test "fails with a scrapepath diagnostic on a staged bad module" {
  run_hook bad/bad.go
  [ "$status" -ne 0 ]
  [[ "$output" == *"scrapepath:"* ]]
}

@test "passes on a clean module" {
  run_hook good/good.go
  [ "$status" -eq 0 ]
  [[ "$output" != *"scrapepath:"* ]]
}

@test "ignores an untouched bad module" {
  run_hook good/good.go
  [ "$status" -eq 0 ]
  [[ "$output" != *"scrapepath:"* ]]
  [[ "$output" != *"bad"* ]]
}

@test "blocks on a load error as well as on a finding" {
  printf 'package bad\n\nfunc Broken() int { return "x" }\n' >"$repo/bad/broken.go"
  rm "$repo/bad/bad.go"
  run_hook bad/broken.go
  [ "$status" -ne 0 ]
}

@test "exits 0 with a notice inside the nix sandbox" {
  cd "$repo"
  NIX_BUILD_TOP=/build run "$HOOK" bad/bad.go
  [ "$status" -eq 0 ]
  [[ "$output" == *"inside the nix build sandbox"* ]]
}

@test "PG_GO_VET_SHOW_PATH=1 shows the go the tool was built with and no nix" {
  [[ -n "${EXPECTED_GO-}" ]] || skip "EXPECTED_GO comes from the flake check"
  cd "$repo"
  run env PG_GO_VET_SHOW_PATH=1 "$HOOK"
  [ "$status" -eq 0 ]
  IFS=: read -ra dirs <<<"$output"
  [[ "${dirs[0]}" == "$EXPECTED_GO/bin" ]]
  found_vet=0
  for d in "${dirs[@]}"; do
    [ ! -e "$d/nix" ] || { echo "nix found in $d"; return 1; }
    [ ! -e "$d/pg-go-vet" ] || found_vet=1
  done
  [ "$found_vet" -eq 1 ]
}

@test "invokes no nix: a caller nix is never run" {
  mkdir -p "$work/fakebin"
  printf '#!/bin/sh\ntouch "%s/nix-ran"\nexit 99\n' "$work" >"$work/fakebin/nix"
  chmod +x "$work/fakebin/nix"
  cd "$repo"
  PATH="$work/fakebin:$PATH" run "$HOOK" good/good.go
  [ "$status" -eq 0 ]
  [ ! -e "$work/nix-ran" ]
}
