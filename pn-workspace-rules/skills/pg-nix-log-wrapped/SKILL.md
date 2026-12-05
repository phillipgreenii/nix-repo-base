---
name: pg-nix-log-wrapped
description: >-
  Use when a nix run (`nix build`, `nix flake check`, `nix eval`, `nix run`, `nix fmt`,
  `darwin-rebuild build`) from an agent or a shell in a pn-workspace repo needs to be observed or
  explained — it describes the PATH shim that records those runs as OpenTelemetry spans and metrics
  without any prefix, the escape hatches and `--check`, and where to look (Tempo TraceQL,
  Prometheus PromQL) when a nix run was slow or failed. Fires on: "why was that nix build slow",
  "which derivations were built vs substituted", "is nix telemetry working", "pg-nix-log-wrapped",
  "nix shim", "nix.invocation", "nix.build span", `nix_derivations`. Do NOT use for
  `pn workspace ...` verbs (pn already routes its own nix calls through the wrapper), for building
  or changing the wrapper itself (Go module `modules/pg-nix-log-wrapped` in phillipg-nix-repo-base),
  or for non-nix commands.
---

# pg-nix-log-wrapped

`pg-nix-log-wrapped` is a **Proxy** at process level in front of `nix` / `darwin-rebuild`. It runs
the command **unchanged** (inherited stdio, same exit code), tails nix's `--json-log-path` activity
stream, and writes it as OpenTelemetry spans and metrics into a spool directory the local collector
reads. It is built to
**fail open**: any setup problem, or telemetry not enabled, and it just `exec`s the command, with
nothing extra on stderr.

## The PATH shim: no prefix needed

`nix` and `darwin-rebuild` on the user `PATH` are shims (symlinks to `pg-nix-log-wrapped`, installed
by the `pg-nix-shim` home-manager module of phillipg-nix-repo-base; design
`docs/superpowers/specs/2026-11-04-pg-nix-shim-design.md`). A plain `nix flake check` therefore
already runs under the wrapper and is recorded; an agent MUST NOT add the prefix by hand and just
runs the command, with its own explicit timeout or `bgrun` for a long one.

- Bypass for one command: `PG_NIX_LOG_DISABLE=1 nix ...` (under root: `sudo env PG_NIX_LOG_DISABLE=1 ...`).
- Bypass permanently: call the real binary by its absolute path.
- Verbs off the shim's allowlist (quick probes such as `nix --version`, `nix path-info`,
  `nix store ping`, and anything else not wrapped) exec the real nix directly; off-allowlist verbs
  do not get the unmatched `--override-input` guard unless opted in.
- Explicit `pg-nix-log-wrapped -- nix ...` stays supported and yields one span set, not two.
- `pn workspace` verbs route their own nix calls through the wrapper; do not prefix `pn` or `pnwf`.
- Telemetry is a per-system runtime setting in `~/.config/pn/telemetry.toml` (`enabled`,
  `spool_dir`, `wrapper_path`; ADR 0028 "Amendment 2026-10-08" and ADR 0044); with `enabled = false` the shim is a
  silent passthrough.

Reference for the details below: `modules/pg-nix-log-wrapped/README.md` and ADR 0030
(`docs/adr/0030-pg-nix-log-wrapped.md`) in phillipg-nix-repo-base.

```mermaid
flowchart TD
    A["About to run a nix command"] --> B["Run it as a plain command<br/>(shim on PATH records it)"]
    B --> H{"Need proof it was observed?"}
    H -->|yes| I["--check, or PG_NIX_LOG_DEBUG=1"]
    B --> J{"Wrapper suspect?"}
    J -->|yes| K["PG_NIX_LOG_DISABLE=1 for one run, report it"]
```

## Explicit invocation

Still supported, and needed where the shim is not on `PATH` (for example `sudo`, which may drop it):

```bash
pg-nix-log-wrapped -- nix flake check
pg-nix-log-wrapped -- nix build --no-link .#darwinConfigurations.<host>.system
```

Synopsis (from `--help`):

```text
pg-nix-log-wrapped [--traceparent TP] [--otel-spool-dir DIR] [--log-dir DIR] [--] CMD ARGS...
pg-nix-log-wrapped --check [--otel-spool-dir DIR] [--log-dir DIR]
```

- Agents SHOULD put `--` before CMD. Wrapper flags stop at the first `--` or the first non-flag
  argument; everything after is CMD's, untouched. A flag the wrapper does not know, placed before
  CMD, is a usage error (exit 2), not a CMD argument.
- CMD is looked up on `PATH`, skipping the wrapper's own file, so a `PATH` shadow cannot recurse.
  A missing CMD exits 127; a non-executable one exits 126.
- CMD's stdout and stderr are inherited, never copied. Piping the output (`| tail`, `| tee`) behaves
  exactly as without the wrapper. CMD's exit code is the wrapper's exit code (`128+n` when CMD dies
  of signal `n`).
- Timeouts still apply. The wrapper does not make a nix run shorter. A long run MUST still use the
  caller's explicit timeout or `run_in_background`; the wrapper only records it.
- Where the spool directory comes from (non-root): `--otel-spool-dir`; then `spool_dir` in
  `~/.config/pn/telemetry.toml`; then `$XDG_STATE_HOME/otel-spool` (else
  `~/.local/state/otel-spool`). Telemetry is on when the flag is given or that file says
  `enabled = true`; `OTEL_EXPORTER_OTLP_ENDPOINT` and an `endpoint` key no longer enable anything,
  and `--otlp-endpoint` is a deprecated no-op that prints one notice. Agents SHOULD NOT pass
  `--otel-spool-dir` by hand in the normal case; the home-manager `phillipgreenii.pn.telemetry`
  option renders that file on every system.
- Joining an existing trace: the wrapper reads `--traceparent`, else `TRACEPARENT`. A malformed
  value starts a fresh root trace.

### When the wrapper is absent

The wrapper is installed on every system that applies the repo-base `pn` home-manager module,
telemetry on or off. It can still be absent on a machine that has not yet applied that module. If
`command -v pg-nix-log-wrapped` fails:

- The agent MUST run nix directly, MUST say once in its report or message that the wrapper was
  absent (not once per command), and MUST NOT block, retry, or try to install it.
- A present wrapper with telemetry **not enabled**, or on a system whose `telemetry.toml` says
  `enabled = false`, also does nothing (it execs CMD). That case is not an error either; use
  `--check` to see why.

### Under `sudo`

- A `pn workspace apply` (ADRs 0038 and 0041) does NOT run the wrapper under sudo: its build is a
  user run, logged to your own `nix-logs` directory. The root rules below apply only to a root nix
  run you start by hand.
- Agents MUST NOT use `sudo` (global rule), and `darwin-rebuild switch` is operator-only. This
  section is for the operator or for `pn`, which handles it.
- `sudo` drops the environment. A root wrapper therefore reads **flags only**: no `TRACEPARENT`,
  never `~/.config/pn/telemetry.toml`. Without `--otel-spool-dir` (or the shim's legacy
  `rootEndpoint` key) a root run is a plain passthrough. With it, the flag's VALUE is ignored: root
  always writes to its own spool `/var/log/pg-nix-log-wrapped-spool` (a sibling of the private log
  directory, root-owned 0755, files 0644, so the user-run collector can read it; a symlink or a
  directory not owned by root there makes root fail open silently).
- A root wrapper ignores `--log-dir` and always logs to `/var/log/pg-nix-log-wrapped` (a
  root-owned, non-symlink directory, mode 0750; otherwise it fails open).
- Use the wrapper's absolute path under `sudo` rather than relying on `PATH` (this machine keeps
  the user `PATH` under `sudo`; others may not), or let `pn` do it. `pn` rewrites
  `sudo darwin-rebuild ...` into `sudo <resolved wrapper> --otel-spool-dir DIR -- darwin-rebuild ...`.

## Escape hatches

| Control                       | Effect                                                                               |
| ----------------------------- | ------------------------------------------------------------------------------------ |
| `PG_NIX_LOG_DISABLE=1`        | exec CMD unmodified (`true` also works)                                              |
| `OTEL_SDK_DISABLED=true`      | exec CMD unmodified                                                                  |
| telemetry not enabled         | exec CMD unmodified                                                                  |
| `PG_NIX_LOG_DEBUG=1`          | print why the wrapper failed open (and spool write errors) to stderr                 |
| `PG_NIX_LOG_FLUSH_TIMEOUT=2s` | bound on the end-of-run export; a stuck spool never costs more                       |
| `--check`                     | print spool dir, writability, backlog, log-dir writability; exit 0 only when healthy |
| `--min-substitute-span=250ms` | shortest substitution that still gets a span (they are always counted)               |
| `--help`, `-h`                | print usage, exit 0                                                                  |

- Agents MAY set `PG_NIX_LOG_DISABLE=1` when the wrapper itself is the suspect (a run that behaves
  differently with it than without it). That is a bug in the wrapper: report it, do not leave it
  disabled silently.
- A **stopped collector never breaks a run**: the wrapper only writes files, the final flush is
  bounded, and data is dropped rather than blocking.

## `--check`

```text
$ pg-nix-log-wrapped --check
spool-dir: /Users/phillipg/.local/state/otel-spool (from default) (writable: yes)
spool-pending: 0 files
log-dir: /Users/phillipg/.local/state/pn/nix-logs (writable: yes)
```

- Exit 0 only when telemetry would actually run. Exit 1 for any of: telemetry disabled by env,
  telemetry not enabled, spool directory not writable, or log directory not writable.
- The `(from flag|file|default|root)` suffix names the source of the spool directory.
- `spool-pending: N files, oldest AGE` counts finished files the collector has not yet picked up;
  a growing backlog is information here (exit stays 0), not a failure.
- `--check` is the detector for a silent fail-open misconfiguration, because a failed-open run prints
  nothing. Run it when asked "is telemetry working", or after a run that produced no data.
- A writable spool does not prove the collector reads it or forwards to Tempo and Prometheus: a
  backlog whose oldest file keeps growing older means the collector is not consuming.

## Where the data goes

Every observed run keeps a filtered copy of nix's JSONL (the retained log) at
`<log-dir>/<utc-ts>-<pid>-<rand>.jsonl` (mode 0600); it omits `type 105`/`106` progress results and
keeps everything else, so it is not a verbatim copy. nix itself writes a scratch
`<utc-ts>-<pid>-<rand>.raw` next to it, deleted when the run ends.
Non-root default: `$XDG_STATE_HOME/pn/nix-logs`, else `~/.local/state/pn/nix-logs`. Root:
`/var/log/pg-nix-log-wrapped` (read with `sudo`; the files are 0600, so admin-group membership alone
is not enough, and a non-root agent sees root runs only as Tempo spans). Each start sweeps its own
directory only: files older than 7 days go first, then oldest-first until under 2 GiB, so a few
oversized logs can push out history younger than 7 days (the retained cap of 64 MiB, flagged by
`nix.log.retained.truncated`, now bounds each file). Parsing stops at 256 MiB of retained bytes
(`nix.log.truncated`). A `.raw` left by a SIGKILLed wrapper is finalized into its `.jsonl` by the next
sweep. A new file appearing in that directory right after a
run is the quickest evidence the wrapper observed it. The reverse does not hold: a log file can have
no span in Tempo, because a spool write failure at the end-of-run flush drops that run's whole batch.

| Signal | Name                      | Notes                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| ------ | ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| span   | `nix.invocation`          | one per wrapped run; `command`, `nix.subcommand` (the operation: `build`, `flake check`, `switch`, ... or `other`), `process.exit.code`, `nix.plan.build`, `nix.plan.fetch` (plan messages), `nix.builds.done`, `nix.builds.expected`, `nix.builds.failed`, `nix.fetch.done`, `nix.fetch.expected` (final aggregate progress, only when seen; differs from the plan when nix stops early), `nix.eval.duration` (seconds from the start to the first non-evaluation activity, i.e. time to first build/fetch activity, NOT total evaluation CPU: lines are stamped at read time and `flake check` interleaves evaluation and builds; equals the whole invocation with `nix.eval.only = true` when nothing was built or fetched), `nix.tailer.lag`, `nix.log.file`; on a non-zero exit error status and `error.type` = `signal` / `hash_mismatch` / `build_failed` / `dependency_failed` / `eval_error` / `other` (closed set) or `nonzero_exit` when nothing more is known; `nix.error.message` (first `error:` message, hashes and URL credentials removed, 200 chars), `nix.failed.drvs` (up to 5), `nix.ignored.eval_cache_busy`, `nix.db_busy`, `nix.build.wait.count` (counts, set when above zero); free text is never a metric label |
| span   | `nix.build`               | one per derivation; `nix.drv.name`; error status and `error.type` (`build_failed`, `dependency_failed`, `hash_mismatch`, `aborted`) on failure; `nix.hash_mismatch.placeholder` = true when the specified hash is the all-A placeholder (still counted failed)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| span   | `nix.substitute`          | `server.address`, `nix.substitute.bytes` (last bytes progress, when seen); only when at least 250 ms (always counted in metrics)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| span   | `nix.build.wait`          | waiting for a lock held by another client                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| metric | `nix.derivations`         | counter, `outcome` = `built` / `substituted` / `failed`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| metric | `nix.build.duration`      | histogram, unit seconds, `status` = `ok` / `error`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| metric | `nix.invocation.duration` | histogram, unit seconds, `command`, `subcommand` (bounded: an allowlisted operation or `other`), `status` = `ok` / `error`, `failure_kind` (closed set as `error.type`, `other` when unknown; present only when `status=error`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |

Resource `service.name` is `pg-nix-log-wrapped` (set in code). `pn`'s own spans use `pn`.

Limits that are real and MUST NOT be papered over:

- **Spans appear at the end of the run**, not live. Builds are held until the invocation ends, so
  an in-progress run cannot be inspected in Tempo; read the live `.raw` scratch file in the log directory for that (the `.jsonl` is only complete once
  the run ends).
- **Derivation names are span attributes only**, never metric labels. "Which derivation was slow"
  is a Tempo question; Prometheus only answers "how many / how long overall".
- The `built` count includes trivial always-local derivations (wrapper scripts, generations), so it
  over-states "built from source".
- Metrics use **delta** temporality (the process is short-lived and exports once). Use
  `increase()` / `rate()`, never a raw series value or `_count` / `_sum` on their own, because
  accumulated values reset whenever the collector restarts.

## Where to look: Tempo (TraceQL)

> **WARNING: a Tempo `/api/search` call WITHOUT `start` and `end` silently searches only the
> ingesters' recent data (about the last 15 minutes) and returns a near-empty answer, with no
> error.** On 2026-10-26 such a call returned 2 wrapper traces where explicit windows return about
> 2,000 per 7 days, and an analysis wrongly concluded that pn traces were missing. Every query below
> MUST go through `pg-tempo-search` (below) or carry explicit `start`/`end` epoch seconds. Tempo
> also rejects a range over 168 h, and a search stops at its `limit`.

For a pn run, start with `pn workspace explain <trace-id>` (no id: the newest `pn workspace update`
run for this workspace): it reads the trace and reports per-repo time, the slowest builds and
anomalies. Use the queries below when you need more than that report gives.

Tempo is local (`http://127.0.0.1:3200` on this machine; it retains 7 days). In Grafana,
use Explore with the Tempo data source and the TraceQL editor (the time picker supplies the
window there). From a shell or an agent, use the helper, which always sets `start` and `end`,
cuts the range into windows of at most 24 h, splits any window that hits the limit, merges the
traces (deduplicated by trace ID) and prints one JSON array:

```sh
pg-tempo-search --lookback 7d --select 'span.nix.drv.name' \
  '{ resource.service.name = "pg-nix-log-wrapped" && name = "nix.build" }' |
  jq '[.[].spans[].durationNanos] | length'
```

It exits 3 (results still printed, warning on stderr) when a 1 h window still hit the limit, so
the answer may be truncated; narrow the query then. Its source is `modules/pg-tempo-search`.

Without the helper, a raw call MUST look like this (`start`/`end` in epoch seconds, at most 168 h
apart; `spss` at most 100). Run `date +%s` first and type its printed value as `end`, and that
value minus 86400 as `start`; the numbers below are placeholders:

```sh
date +%s
curl -sG "http://127.0.0.1:3200/api/search?start=1767000000&end=1767086400&limit=1000&spss=100" \
  --data-urlencode 'q={ resource.service.name = "pg-nix-log-wrapped" && name = "nix.build" }'
```

The first two recipes are the
ADR 0028 ones (verified against Tempo 2.10.5); the duration and error filters are standard TraceQL
that this skill's author did NOT run against a live Tempo, so treat them as starting points. The
TraceQL below is the query only: run it through the helper or add `start`/`end`.

```text
{ resource.service.name = "pg-nix-log-wrapped" && name = "nix.build" }
```

```text
{ name = "pn.verb" } >> { name = "pn.repo" } >> { name = "pn.exec" } >> { name = "nix.invocation" } >> { name = "nix.build" || name = "nix.substitute" }
```

Slow or failed runs (starting points):

```text
{ resource.service.name = "pg-nix-log-wrapped" && name = "nix.invocation" && duration > 5m }
{ resource.service.name = "pg-nix-log-wrapped" && name = "nix.build" && duration > 2m }
{ resource.service.name = "pg-nix-log-wrapped" && name = "nix.invocation" && status = error }
{ resource.service.name = "pg-nix-log-wrapped" && name = "nix.build.wait" }
```

- Open the matching trace and read `nix.build` spans' `nix.drv.name` for which derivation was slow.
- `nix.build.wait` is time lost to a lock held by another client (a concurrent nix run).
- Tempo's search API rejects `spss` above 100 and rejects `| select(span:startTime, span:duration)`
  (a parse error in 2.10.5): the search results already carry start time and duration.
- The span duration field in a search response is `durationNanos` (a string of nanoseconds), NOT
  `durationNs`; spans are in `.traces[].spanSet.spans[]` (or `.spanSets[].spans[]`), with
  `startTimeUnixNano` and `attributes` of `{key, value: {stringValue | intValue}}`. `pg-tempo-search`
  returns `durationNanos` as a number and the selected attributes as plain `"key": value` pairs on
  each span.

## pn span attributes that explain a run

Beyond duration, pn's own spans say what a run did. Use them in TraceQL, e.g.
`{ name = "pn.repo" && span.pn.apply.rebuild = false }` for skipped applies,
`{ name = "pn.hook" && span.pn.hook.when = "post" }` for hook time, or
`{ name = "pn.exec" && span.pn.exec.wrapped = false }` for nix calls that lost the wrapper (starting points, not run against a live Tempo).
Attributes are on spans only, never metric dimensions. Full description: `modules/pn/README.md`
("Rebuild, hook and exec span attributes").

| Span         | Attribute                      | Values and meaning                                                                                                                                                                                                                                                                                                 |
| ------------ | ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `pn.repo`    | `pn.terminal`                  | The terminal repo key the verb builds or applies.                                                                                                                                                                                                                                                                  |
| `pn.repo`    | `pn.hostname`                  | The `{hostname}` the command template used.                                                                                                                                                                                                                                                                        |
| `pn.repo`    | `pn.builder`                   | The `{builder}` (activation tool) the template used, e.g. `darwin-rebuild`.                                                                                                                                                                                                                                        |
| `pn.repo`    | `pn.override.count`            | How many `--override-input` pairs pn passed.                                                                                                                                                                                                                                                                       |
| `pn.repo`    | `pn.apply.force`               | `true` only for `apply --force` (always `false` for build).                                                                                                                                                                                                                                                        |
| `pn.repo`    | `pn.apply.rebuild`             | Apply's skip-gate verdict: `false` for a skipped apply (about 1 s), `true` for a real rebuild. For `build` it is the read-only "apply would" verdict. Absent when the gate itself failed.                                                                                                                          |
| `pn.repo`    | `pn.apply.rebuild_reason`      | Why: `forced`, `dirty`, `head_changed`, `no_record` or `unchanged`.                                                                                                                                                                                                                                                |
| `pn.repo`    | `pn.plan.build`                | Derivations nix planned to build (bead pg2-sdbhh4.10; see the build-plan section).                                                                                                                                                                                                                                 |
| `pn.repo`    | `pn.plan.fetch`                | Paths nix planned to fetch (same bead).                                                                                                                                                                                                                                                                            |
| `pn.verb`    | `pn.update.scope`              | `siblings`, `flake` or `full`: how much `pn workspace update` relocks (set on the verb span of an update only).                                                                                                                                                                                                    |
| `pn.relock`  | `pn.relock.kind`               | `siblings` or `flake`. One `pn.relock` span per relock of a repo's flake inputs, a child of `pn.repo`; `full` scope emits one `flake` span after `update-locks.sh`.                                                                                                                                                |
| `pn.relock`  | `pn.relock.changed`            | How many inputs the relock moved: a count for `flake`; 0 or 1 for `siblings` (the sibling propagation reports only whether anything changed). The span is Error when the relock failed.                                                                                                                            |
| `pn.ul.step` | `pn.ul.step.name`              | The `update-locks.sh` step, from a `UL_STEP` stdout line. One `pn.ul.step` span per line, a child of `pn.repo`, started at the step's own start time and ended at start plus its duration.                                                                                                                         |
| `pn.ul.step` | `pn.ul.step.outcome`           | `ok`, `skipped`, `deferred`, `transient`, `failed` or `aborted`; the span is Error for `failed` and `aborted`.                                                                                                                                                                                                     |
| `pn.hook`    | `pn.hook.when`                 | `pre` or `post`. One `pn.hook` span per fired hook event, a child of `pn.verb` (outside every `pn.repo`), so hook time is no longer hidden in the verb duration. An event with no matching hook has no span.                                                                                                       |
| `pn.hook`    | `pn.hook.name`                 | The pn command the event belongs to (`apply`, `rebase`, ...), not the hook command line.                                                                                                                                                                                                                           |
| `pn.hook`    | `process.exit.code`            | The failing hook command's exit status (1 when it has none), 0 on success. A post-hook failure is warn-only for the command but still marks the span Error.                                                                                                                                                        |
| `pn.exec`    | `pn.exec.subcommand`           | Closed allowlist, `other` otherwise: `darwin-rebuild build\|switch\|activate\|check`, `nixos-rebuild build\|switch\|test\|boot`, `nix-env`, `nix-store`, `nix build\|eval\|fmt\|run\|path-info\|flake check\|flake update\|flake lock\|flake metadata\|store gc`. Tells `sudo darwin-rebuild switch` from `build`. |
| `pn.exec`    | `pn.exec.wrapped`              | Set on a call that asked to run under `pg-nix-log-wrapped`: `true` if it did.                                                                                                                                                                                                                                      |
| `pn.exec`    | `pn.exec.wrap_skip_reason`     | When `pn.exec.wrapped` is `false`: `telemetry_off`, `no_spool_dir`, `no_wrapper_path`, `unrecognized_form`, `sudo_wrapper_not_in_store`, `wrapper_not_absolute` or `wrapper_not_executable`. A lost wrapper no longer looks like a missing nix run.                                                                |
| `pn.exec`    | `error.type`, `process.signal` | `error.type=signal` and `process.signal` (`SIGINT`, `SIGTERM`, ...) when the command exited 130, 143 or died on a signal (exit status -1). `pn.verb` marks 130 and 143 the same way.                                                                                                                               |

These are span attributes only. `pn.command.duration` keeps its `pn.verb` and `status` dimensions
and gains none of them (cardinality). The `pn.exec.subcommand` normalizer looks through a leading
`sudo`, then `env` with `-i` and `NAME=VALUE` tokens, and takes the basename of an absolute `argv[0]`
(so `sudo env -i HOME=... nix-env ...` and `sudo <out>/sw/bin/darwin-rebuild activate` are named
correctly); flag values are skipped with the same table the nix deny-list uses. None of this changes
argv: the attributes are observations only.

## Where to look: Prometheus (PromQL)

Prometheus receives the metrics through the collector. Names below are the ones the Phase 2 plan
derived from the collector's translation (dots become underscores, no unit suffix, a counter gets
no `_total`). **They were not re-queried against a live Prometheus when this skill was written**;
confirm with the metric browser in Grafana Explore if a query returns nothing.

```promql
# derivations built locally vs substituted from a cache, per hour
increase(nix_derivations{outcome="built"}[1h])
increase(nix_derivations{outcome="substituted"}[1h])

# failed derivations
increase(nix_derivations{outcome="failed"}[1d])

# p95 of a whole wrapped invocation, by command (nix, darwin-rebuild)
histogram_quantile(0.95, sum by (le, command) (rate(nix_invocation_duration_bucket[1h])))

# p95 by operation (subcommand: build, eval, flake check, fmt, switch, ... or other)
histogram_quantile(0.95, sum by (le, command, subcommand) (rate(nix_invocation_duration_bucket[1h])))

# non-zero invocations
sum by (command) (increase(nix_invocation_duration_count{status="error"}[1d]))

# non-zero invocations split by operation
sum by (command, subcommand) (increase(nix_invocation_duration_count{status="error"}[1d]))

# failed invocations split by why (failure_kind: build_failed, dependency_failed, hash_mismatch, eval_error, signal, other)
sum by (command, failure_kind) (increase(nix_invocation_duration_count{status="error"}[1d]))

# p95 of a single local derivation build
histogram_quantile(0.95, sum by (le) (rate(nix_build_duration_bucket[1h])))
```

Prometheus answers trends. For the one slow run an agent just made, go to Tempo.

## What this skill does not cover

- A Grafana dashboard for these metrics is built by a separate bead (`pg2-kqrrs.12`). This skill
  does not assume it exists or name its uid; look for it in Grafana rather than citing it.
- The workspace CLAUDE.md rule and the subagent-brief rule (a nix run in a brief gets the wrapper
  and a timeout) are a sibling bead (`pg2-kqrrs.11`), not part of this skill.
- An advisory hook in the tool approver is deferred to Phase 8 findings.
