# Go daemons

This page is the convention page for Go daemons in the workspace repos: services that run under
launchd. It sets two kinds of requirements: the opt-in pprof endpoint, and bounded, crash-safe
shutdown. It owns the Home-Manager/darwin module requirements below. The capture recipe, how to read
a profile, and the warning about goroutine dumps live in the
[Go daemon profiling runbook](go-daemon-profiling-runbook.md); this page links there instead of
repeating them.

Contents: [Overview](#overview), [Shared package](#shared-package),
[Daemon requirements](#daemon-requirements), [Shutdown requirements](#shutdown-requirements),
[Module requirements](#module-requirements),
[Profiling a running daemon](#profiling-a-running-daemon), [Related](#related).

## Overview

A Go daemon under launchd has two conventions. First, it opens a profiling listener only when its
`<DAEMON>_PPROF_ADDR` environment variable is set; the module that deploys the daemon sets that
variable by default, so profiling is available on a deployed daemon without a rebuild. Second, it
stops within a bounded time when launchd sends SIGTERM, so a restart during `pn workspace apply`
never leaves the old instance holding a lock the new instance needs.

```mermaid
flowchart LR
  M["module: pprof.enable (default true)"] --> R["launchd registry serviceConfig.EnvironmentVariables"]
  R --> V["DAEMON_PPROF_ADDR = XDG_STATE_HOME/daemon/pprof.sock"]
  V --> D["daemon opens pprof listener via pprofserver"]
```

## Shared package

A Go daemon MUST use `github.com/phillipgreenii/x/pprofserver` to open the endpoint, rather than
wiring `net/http/pprof` itself. The package implements the daemon requirements below.

## Daemon requirements

The decision is recorded in
[ADR 0034](adr/0034-opt-in-pprof-endpoint-for-go-daemons.md). In summary, a daemon:

- MUST open no listener unless `<DAEMON>_PPROF_ADDR` is set.
- MUST accept only an absolute unix-socket path or a loopback `host:port`, and MUST refuse anything
  else with one stderr line while it keeps running.
- MUST create the socket mode 0600, replace a stale socket, and never remove a regular file.
- MUST serve the pprof routes on its own mux with no write timeout.

## Shutdown requirements

A daemon that is stopped while it is busy (a long sweep, a child process, a database call) can
outlive launchd's `ExitTimeOut`; launchd then SIGKILLs the job while a detached process still holds
its lock, and the replacement instance crash-loops. A Go daemon:

- **S1** MUST hold one root context, cancelled on SIGTERM, and hand it to every goroutine, loop,
  child process and server through one named helper built on `errgroup`. No component MAY start a
  goroutine that the root context cannot stop.
- **S2** MUST check the context inside every loop at natural boundaries (between files, between
  batches, between retries), MUST make every wait cancellable, and MUST leave consistent state when
  it stops early.
- **S3** MUST start child processes with `exec.CommandContext` and a `WaitDelay`.
- **S4** MUST release its lock last. Between "stop" and "lock released" it MAY run only a bounded
  checkpoint, such as a flush with a timeout.
- **S5** MUST bound shutdown with a deadline. When the deadline passes, it MUST log what was in
  flight and exit non-zero. The deadline plus 7 s MUST NOT exceed launchd's 60 s `ExitTimeOut` cap.
- **S6** MUST make the hard exit of S5 crash-safe: the next start MUST recover without losing user
  data, and the exit MUST NOT fall inside an operation that cannot be recovered (finish or skip a
  candidate between steps, never abort inside one).
- **S7** MUST log `shutdown_signal` when shutdown begins, one `shutdown_phase` per step with its
  duration, `shutdown_complete` on a clean stop, and `shutdown_overrun` (naming the phase and the
  in-flight work) on a deadline exit. A long-lived loop SHOULD also log `loop_started` and
  `loop_stopped`. A daemon that uses `x/lifecycle` (`github.com/phillipgreenii/x`, package
  `lifecycle`) gets all six events without hand-rolling them; a daemon that does not MUST emit the
  same names.
- **S8** SHOULD test shutdown with `testing/synctest` or short real timeouts, and SHOULD check for
  leaked goroutines with `goleak`. A test of a cancellable wait MUST fail when its fix is reverted.

A stateless exporter that holds no lock and exits on default SIGTERM within the bound conforms; it
needs no root context or phase logging.

### Recommended tooling

| Need                    | Use                                                                                     |
| ----------------------- | --------------------------------------------------------------------------------------- |
| Signal to cancellation  | `signal.NotifyContext`, one per process                                                 |
| Second signal kills     | `context.AfterFunc(ctx, stop)` so a second SIGTERM gets default handling                |
| Goroutine lifecycle     | `golang.org/x/sync/errgroup`                                                            |
| Deadline watchdog       | `context.AfterFunc` plus `time.AfterFunc` plus `os.Exit`                                |
| Child process           | `exec.CommandContext` with `cmd.WaitDelay`                                              |
| Database calls          | the `*Context` methods (`QueryContext`, `ExecContext`, ...)                             |
| Leak checks in tests    | `go.uber.org/goleak`                                                                    |
| Dropped contexts (lint) | `golangci-lint` `contextcheck`                                                          |
| Test time               | `testing/synctest` for a bare seam on a real clock, or a real clock with short timeouts |

### Shutdown flow

```mermaid
flowchart TD
  SIG["SIGTERM"] --> CANCEL["root context cancelled; stop() restores default signals"]
  CANCEL --> WD["watchdog starts: deadline"]
  CANCEL --> CLOSE["close phases, each logs shutdown_phase; shutdown_signal logged at cancel"]
  CLOSE --> A["stop servers, exporters, watchers"] --> B["loops see the context and return"] --> C["errgroup Wait"] --> D["flush state, bounded checkpoint"] --> E["release lock"] --> DONE["shutdown_complete, exit 0"]
  WD -->|"deadline first"| OVR["shutdown_overrun, exit non-zero"]
```

## Module requirements

Every Home-Manager (or darwin) module that deploys a Go daemon:

- MUST expose `pprof.enable`, and its default MUST be `true`.
- MUST set the daemon's `<DAEMON>_PPROF_ADDR` environment variable to
  `$XDG_STATE_HOME/<daemon>/pprof.sock` through the launchd registry's
  `serviceConfig.EnvironmentVariables`.
- SHOULD set the variable only while `pprof.enable` is `true`.
- MUST set `serviceConfig.ExitTimeOut` greater than the daemon's shutdown deadline and no more than
  60 s. launchd silently clamps a larger value to 60 s (measured on macOS 26 / Darwin 25.6.0), so a
  larger value does not buy more time. The pg-router launchd module in `nix-agent-support` is the
  precedent.
- MUST, when a wrapper script backgrounds the daemon, forward TERM to it and wait for it, so launchd's
  signal reaches the daemon and the job stays alive until the daemon exits.
- MUST NOT run at `ProcessType = "Background"` when the daemon serves requests (a scrape, an RPC or
  HTTP call, a webhook, a reverse-proxied port, a launchd Sockets or MachServices endpoint): use
  Standard (the band pg-router and dolt use), and push heavy work to `taskpolicy -b` children. A
  Background job MUST declare `backgroundBand.{serves,reason}`; a serving Background job also needs
  the operator decision in `decision`. The shared rule is `lib.launchdBackgroundBand` (rule ids
  LB1 to LB4), described in nix-personal ADR 0063.

## Metrics path requirements

A scrape handler (an `http.Handler` mounted at `/metrics`) and a gauge callback (a Prometheus
`GaugeFunc` or collector, or an OpenTelemetry observable callback) run on the scraper's schedule and
inside its timeout. The decision is recorded in
[ADR 0048](adr/0048-scrape-handlers-and-gauge-callbacks-serve-cached-values.md). The
`pg-go-vet` checker (rule `scrapepath`) enforces it, and every diagnostic links to this section.

Operator ruling (Phillip, 2026-12-03, verbatim): "i thought this came up before. exporters should
not tie the retrieval of the exported information to the promtheus call. they should be independent
so things like this don't happen." Collecting the exported information and serving it are
independent: a scrape never triggers or waits for collection.

A scrape-path function falls in one of two classes:

- **Cached**: it reads a snapshot a background goroutine already built. It MAY run on the scrape path.
  This is the only class allowed for collection work.
- **Coupled**: it does live collection, or can wait on something the scrape does not control, for
  example a lock a builder holds while it collects. It MUST NOT run on the scrape path, even with a
  deadline: a bounded scrape still misses under host load and the series go missing.

A deadline-bounded wait on a collector (as pg-desk's bounded collectors inside its 30 s snapshot
build) MAY exist only inside a background pass, never on the request path.

Requirements:

- A daemon MUST use `scrapesnap.Poller` from
  `github.com/phillipgreenii/x/scrapesnap` for values that need live collection, and MUST NOT do
  live collection from a scrape handler or callback: the scrape serves cached values only, and
  collection belongs in the Poller's background pass (ADR 0048). It MUST publish the
  freshness series the package provides, so a stale snapshot is visible.
- Every root package (one that mounts a `/metrics` handler or registers a gauge callback) MUST carry
  a `scrapetest` test that proves the scrape returns within its deadline while the builder is stuck.
- Push-mode OpenTelemetry callbacks MUST follow the same rule as scrape handlers.

### Directives

A reviewed exception is a line comment on the root:

```go
//scrapepath:offpath test=<TestName> <reason>
```

`offpath` says only a background builder ever collects this root. The former `bounded` form is
retired: it is reported as an invalid directive and no longer suppresses a finding. Waits that are
not collection (a channel receive with a timeout) are not slow sinks, so they need no directive. A directive is valid only with a non-empty reason and a `<TestName>` defined in an
untagged test file in the same directory. Invalid or unused directives are themselves reported. There
is no exclude list.

## Profiling a running daemon

For the capture recipe, reading the output, and the warning about goroutine dumps, follow the
[Go daemon profiling runbook](go-daemon-profiling-runbook.md), in particular its sections
"Capture a CPU profile with curl over a unix socket" and "Do not use SIGQUIT for a goroutine dump".

## Related

- [ADR 0034](adr/0034-opt-in-pprof-endpoint-for-go-daemons.md): the decision to adopt the standard.
- [Go daemon profiling runbook](go-daemon-profiling-runbook.md): capture and reading profiles.
- [ADR 0048](adr/0048-scrape-handlers-and-gauge-callbacks-serve-cached-values.md): the scrape-path rule.
- [Go convention for time in tests](go-testing-time.md): `testing/synctest` first, injected clock for persisted or cross-process time.
