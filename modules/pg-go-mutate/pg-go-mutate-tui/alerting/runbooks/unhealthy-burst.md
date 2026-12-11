# pg-go-mutate-tui burst of unhealthy packages

## What it means

More than 5 files were reported unhealthy (failing tests or vet before mutation) in the last 15 minutes (`pg-go-mutate-tui-unhealthy-burst`, warning, from `pg_go_mutate_tui_run_result_total{status="unhealthy"}`). A burst this size points at an environment problem rather than isolated per-package test gaps, and the affected runs produce no mutation results.

## Where to check

- Open the failed runs in the TUI and read the first failing test or vet message of each.
- Run `go vet ./...` and `go test ./...` by hand in one of the affected packages.
- Compare `go version` and the `gomu` version with the last healthy run.

## Possible causes

- A toolchain change (Go or `gomu` upgrade, a missing module cache, an unreachable module proxy) broke every package at once.
- A failing dependency or generated file shared by the packages in the run.
- A sandbox or disk condition (full disk, read-only build cache) that fails every test run.

## Not caused by

An idle period between TUI sessions or a host sleep: the rule reads a counter window and is gated on Prometheus scraping itself, so replayed samples after a wake do not fire it.

## Resolution

Fix the shared cause (restore the toolchain or cache, repair the shared dependency, free the disk), then re-queue the unhealthy files from the TUI. The alert resolves once the 15 minute window holds 5 or fewer unhealthy results.
