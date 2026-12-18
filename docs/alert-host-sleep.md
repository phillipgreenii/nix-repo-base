# Alert rules and host sleep

This page is the convention page for how an alert rule survives the host sleeping. Every alert rule
declares a `sleep_class` annotation, and the class decides which gate or bridge the rule needs. The
decision is recorded in [ADR 0047](adr/0047-alert-rules-declare-a-host-sleep-class.md), which is
Proposed: accepting it is the operator's call in review and gates nothing.

Contents: [Host facts](#host-facts), [Failure classes](#failure-classes), [Classes](#classes),
[Choosing a class](#choosing-a-class), [Waivers](#waivers), [Shape table](#shape-table),
[Accepted forms](#accepted-forms), [Sizing](#sizing), [Rejected forms](#rejected-forms),
[Checks](#checks), [Test obligations](#test-obligations), [monotonicAges](#monotonicages),
[The Loki gap](#the-loki-gap), [Porting](#porting), [Related](#related).

## Host facts

On 2026-12-01 about 15 alert rules were researched and fixed one at a time for the same few
mistakes. Each mistake follows from four host facts.

1. While macOS sleeps, Prometheus scrapes nothing, itself included. On AC power the host takes an
   hourly Maintenance Sleep, which leaves a 7 to 10 minute scrape gap. On battery the gaps reached 77
   minutes, broken by DarkWakes of 8 to 31 seconds.
2. After a wake, Grafana replays the evaluations it missed, at their original timestamps. So the
   sleep itself satisfies `for`: one observed rule went Pending at 10:28:50Z and Alerting at
   10:30:50Z, both inside a sleep from 10:24:47Z to 10:32:22Z. This replay is Grafana-specific.
3. Ages based on wall-clock stamps (`time() - stamp`, or a `*_age_seconds` computed from a stamp)
   keep growing while the host sleeps. pg-router's source age, on its awake clock, does not.
4. After a gap longer than 5 minutes an instant query returns nothing, and the rule goes to NoData:
   - With `noDataState: OK` the rule resolves and `for` starts again, so one outage becomes many
     episodes (one outage produced 8 rules and 13 issues).
   - With `noDataState: Alerting`, an empty result fires. A gate that empties the result therefore
     does not help such a rule.

## Failure classes

These facts produce three failure classes.

- **Staleness and rate rules fire falsely during or right after a sleep.** They need a self-scrape
  gate sized to `for` and to the event window, with the absence written into the expression
  (`noDataState: OK`).
- **Persistent-condition rules flap.** They need their value carried across the gap (a window of at
  least 15m, or `keepFiringFor`). An awake gate is the wrong fix for them because it adds NoData.
- **Rules can fire on known by-design pauses.** pg-router producer load backoff is one. Resource
  holds counted with an event counter are another.

## Classes

Every alert rule carries the annotation `sleep_class` with one of the values below. It is an
annotation, not a label, so fingerprints are unchanged. The annotation survives the Prometheus port
as an ordinary annotation, and `keep_firing_for` is read as `keepFiringFor`.

| Class        | Meaning                                                                                                       | Requirement                                                                        |
| ------------ | ------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `staleness`  | A sleep can make the rule true while nothing is wrong (wall-clock age, absence, a target's `up`, a dead-man). | An awake gate, with the absence written into the expression and `noDataState: OK`. |
| `rate`       | A ratio or count over a counter window, where events bunch at a wake.                                         | A gate that covers the window.                                                     |
| `persistent` | A real condition that stays true across a sleep, where a resolve and re-fire is noise.                        | A bridge. It MUST NOT have an awake gate.                                          |
| `event`      | A discrete occurrence. Resolving during a sleep is acceptable.                                                | None.                                                                              |

## Choosing a class

```mermaid
flowchart TD
    A["New or changed alert rule"] --> B{"Is the condition a real state that<br/>stays true across a sleep?"}
    B -- yes --> P["persistent<br/>bridge: keepFiringFor 15m or more,<br/>or windows of 15m or more<br/>NO awake gate"]
    B -- no --> C{"Can a sleep make the rule true<br/>while nothing is wrong?<br/>(wall-clock age, absence, up, dead-man)"}
    C -- yes --> S["staleness<br/>awake gate + absence in the expression<br/>noDataState: OK"]
    C -- no --> D{"Is it a ratio or count over a<br/>counter window?"}
    D -- yes --> R["rate<br/>gate that covers the window"]
    D -- no --> E["event<br/>resolving during a sleep is fine"]
```

When the choice is unclear, run the tool's `--suggest` mode: it prints the shape-inferred class per
rule uid to standard output, exits 0 and writes nothing.

## Waivers

The optional annotation `sleep_waive: "<H2|H3|H4|H6> <kind>: <path>:<line>"` waives one check on one
rule.

- The kinds are a closed list kept in the tool and on this page:
  - `deadline`: the rule compares against a fixed point in time, for example `time() -
cert_expiry`.
  - `self-liveness`: the circular `prometheus-self-liveness` rule, which cannot be gated on the
    scrape it measures.
- The `<path>:<line>` is the evidence that the rule is correct as written. H1-WAIVER rejects any
  other kind, a missing `<path>:<line>`, or a bead id.
- A waiver cannot express "pre-existing". A pre-existing violation is fixed, by the migration
  packets or by its owning change, before its repo enables the check.
- A waiver that the named check no longer needs is rejected as stale (H1-STALE-WAIVER), and a repo
  may hold at most `waiverCeiling` waivers (H1-CEILING).
- Monotonic ages are not waived per rule; see [monotonicAges](#monotonicages).

## Shape table

Check H2 compares the declared class with the shape of the value path, on the parsed expression.

| Shape on the value path                                                                                                         | Allowed classes                    |
| ------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------- |
| `absent()` or `absent_over_time()`; `noDataState: Alerting`; `up{job="<x>"}` (x other than prometheus) compared `== 0` or `< 1` | staleness                          |
| `time() - <selector>` compared with `>` (in the expression, or as refId C `gt`)                                                 | staleness (or a `deadline` waiver) |
| `<metric>_age_seconds` compared with `>`, where the metric is not on `monotonicAges`                                            | staleness                          |
| a dead-man: `X unless on() (<counter window> > 0)`                                                                              | staleness, rate                    |
| the value is a counter window (the E functions)                                                                                 | rate, event                        |
| the value is a ratio of two counter windows                                                                                     | rate                               |
| any rule with `for` of 30m or more                                                                                              | not event                          |
| anything else                                                                                                                   | any (`--suggest` gives a hint)     |

Definitions, on the abstract syntax tree after normalization (redundant parentheses removed,
matchers sorted, either quote style accepted, numbers compared as numbers):

- **Value path.** From the root, go into each arm of `or`, the left operand of `and` and `unless`,
  both operands of arithmetic, and the arguments of aggregations and functions. The right operand of
  `and` or `unless` is a filter, not the value.
- **Gated.** Every root or arm is either a constant `vector(c)`, or has an accepted gate as the
  right operand of an `and on()` on the left spine of its `and`/`unless` chain. The additive form
  also counts: `a + on() ((vector(1) unless on() (G5)) or vector(0))` on the left spine of the
  arm's `+` chain.
- **E.** The largest range of `increase`, `rate`, `irate`, `delta` or `changes`, or of
  `count_over_time` or `sum_over_time` over a series other than `up`, on the value path or in a
  filter.

## Accepted forms

| Form                | Abstract syntax tree                                                                                                                                  |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| G5                  | `sum_over_time(up{job="prometheus"}[5m]) >= 8`, or the additive form above                                                                            |
| G60                 | `sum_over_time(up{job="prometheus"}[1h]) >= 60`                                                                                                       |
| GW(W)               | `min_over_time((sum(sum_over_time(up{job="prometheus"}[5m])) or vector(0))[W:1m]) >= 8`                                                               |
| GC(W, N)            | `unless on() (max(count_over_time(<sel>[W])) < N)`, or `and on() (count_over_time(<sel>[W]) >= N)`, where `<sel>` names a metric the value path reads |
| Bridge (persistent) | `keepFiringFor` of 15m or more, or every selector on the value path sits inside a range function or subquery whose range is 15m or more               |

### Constants

The constants assume the 30s self-scrape. They live in one table in the tool and on this page.

| Constant       | Value                                                               | Used by  |
| -------------- | ------------------------------------------------------------------- | -------- |
| Gate threshold | 8 samples of `up{job="prometheus"}` in 5m                           | G5, GW   |
| Long gate      | 60 samples of `up{job="prometheus"}` in 1h                          | G60      |
| Coverage floor | N >= 0.4 x W / 30s (for example 50 of 120 samples over a 1h window) | GC(W, N) |

## Sizing

Check H4 sizes the gate against `for` and E.

- **`for` under 30m.** G5 is allowed only when E < `for` + 5m. Otherwise use GW or GC with W >= E.
  The reason: G5 opens 5m after a wake, and wake-time events stay in the window until wake + E. This
  reproduces two observed cases: E of 30m with `for` of 10m, and E of 1h with `for` of 15m.
- **`for` of 30m or more.** Use G60, or GC with W >= max(E, 1h). G5 and GW close at every hourly
  sleep and reset `for`.

### Sizing under native Prometheus evaluation

The bounds above do not depend on Grafana's replay, so the H4 thresholds stand. Derivation, for a
G5-gated rule with a `for` of F and an E window, where a wake is at time w and the gate needs 8
samples at a 30s scrape:

1. The gate (8 samples in 5m) is false until the 8th post-wake sample, at w + 4m, and is
   conservatively taken as w + 5m. Call that g = 5m.
2. The first evaluation with the gate and the value both true sets `active_at` to a time of at least
   w + g. Prometheus fires when an evaluation at time t has t - `active_at` >= F, so the earliest
   firing time is w + g + F. The evaluation interval only delays firing past that, never earlier.
3. Wake-time events leave an E window at w + E, so the value is false from then on and the pending
   alert resets. No false firing requires w + E <= w + g + F, that is E <= F + 5m. The tool rejects
   E >= F + 5m, which is the strict side of the same bound: for F = 5m and E = 30m, 30m >= 10m is
   rejected (the tips-stale case, which needs GW(30m) or GC(30m, N)).
4. GW(W) opens at w + g + W (every 1m step of the subquery needs the gate), so W >= E opens it
   after the events left: w + 5m + 30m > w + 30m. G60 and a GC with W >= max(E, 1h) are likewise
   independent of the evaluator.

What native evaluation changes, and why H4 is unaffected:

- Prometheus evaluates nothing while the host sleeps, so a replay cannot satisfy `for` during the
  sleep. The first evaluation after the wake can compare `for` against wall-clock time, but a gated
  rule's expression is empty then (no samples in the last 5m), so the pending alert resets and the
  gate decides the outcome exactly as with Grafana.
- A `keep_firing_for` is likewise compared with the wall clock at the first evaluation after a wake,
  so a bridge of 15m does not carry across a sleep of 15m or more. That concerns H6 and the bridge
  size, not H4; the 7 to 10 minute AC sleeps stay bridged.

The native negative fixture `h4-native-tips-stale-g5` holds the worked case: G5 with a `for` of 5m
and an E of 30m in a native rule file is rejected with H4-GATE-WINDOW.

## Rejected forms

H5 rejects these forms in any rule. Each entry says what happened, with the file and line where it
was seen on 2026-12-01.

- **The host_power full-wake comparison.** Five rules carried the clause
  `host_power_last_wake_timestamp_seconds{kind="full"} > on() host_power_last_sleep_timestamp_seconds`
  (in pg-router's `alerts.yaml` at lines 119 and 2497, pg-gwm's `alerts-reaper.yaml` at line 75, and
  the pg-connector rule files `pg-connector-github-alerts.yaml` at line 90 and
  `pg-connector-issue-jira-daemon-alerts.yaml` at line 92). The metrics do not mean what the clause
  assumes, and a change titled "alerts: gate pg-router, pg-gwm and pg-connector rules on Prometheus
  self-scrape" (patch-id `962cda5c18c16e83b8931da22daa645eac960bac`) replaced it with the self-scrape
  gate.
- **`host_user_presence_state` in a gate.** Support-apps' `host-activity/network-alert.nix` at line
  50 gated on it as well as on an instant `up`. Presence does not track the sleeps that break the
  rule.
- **`count_over_time(up{job="prometheus"}[30m]) > 20`.** The pg-repo-runner tips-stale rule
  (`alerts.yaml` at line 111) landed with it. Two later investigations of consumer-stuck rules showed
  it misses short AC sleeps.
- **An instant `up{job="prometheus"} == 1`.** It fires in the dark-wake case, where the scrape is up
  for seconds between long sleeps. It is still in support-apps: `app-signing/alerting-template.nix`
  at line 53 (used by 5 rules), `host-activity/battery-alert.nix` at line 41,
  `host-activity/network-alert.nix` at line 50, and `host-activity/self-alerts.nix` at line 91
  (`stackIngesting`, used by host-activity-stale at line 111 and host-activity-collector-stale at
  line 132).

### Evidence for the accepted forms

- **G5.** All 20 recorder daemon-down episodes of one investigation were sleep. A 30-minute gate
  would still have paged 11 of them, and an instant gate fires on the dark-wake case. The recorder
  rule landed in the additive form at `pg-claude-code-recorder/grafana/alerting/alerts.yaml:77`. The
  pg-keep-awake rule at `packages/pg-keep-awake/grafana/alerting/alerts.yaml:82` uses the form
  `((V) and on() (G5)) or vector(0)`, pinned by `pg-keep-awake/check-alert-rules.sh:66-68`. The
  pg-router rule at `pg-router/grafana/alerting/alerts.yaml:2304` had a comment assuming `for: 5m`
  absorbs a wake. It does not. The rule at `alerts.yaml:2686` showed that promtool tests at
  `interval: 1m` can never reach 8 samples.
- **G60.** `sum_over_time(up{job="prometheus"}[1h]) >= 60` at `pg-router/.../alerts.yaml:1969`. A
  5-minute gate resets `for: 1h`, because only 12 of 88 awake stretches lasted 60 minutes or more.
- **GW.** `min_over_time((sum(sum_over_time(up{job="prometheus"}[5m])) or vector(0))[30m:1m]) >= 8`
  at `pg-connector/grafana/alerting/pg-connector-github-alerts.yaml:340`, for a 30m `increase()`. An
  instant gate missed 3 of 8 episodes.
- **GC.** `unless on() (max(count_over_time(pg_desk_hydrations_total{type="pr"}[1h])) < 50)` in
  rule `pg-desk-pr-hydrate-dead-man` (`pg-desk/grafana/alerting/alerts.yaml`, rule at line 1403).
- **Persistent rules (an awake gate is the wrong direction).**
  - A gate-held rule flapped at every hourly sleep. The fix is a 30m window and
    `pg_router_requirement_blocked_seconds_total` instead of `pg_router_requirement_blocked_total`;
    `pg-router/.../alerts.yaml:1684` still reads `[10m]` and the old counter.
  - `pg-desk-pr-hidden-open-anchor` (`pg-desk/.../alerts.yaml:1459`) flaps hourly; the fix is
    `last_over_time[30m]`.
  - `pg-desk-sources-stale` (rule at line 181) had 30 episodes from one outage; the fix is
    `keepFiringFor: 15m`.
  - `loki-wal-disk-usage-high` flaps; its proposed fix is `max_over_time[3m]`.
- **By-design causes.** The consumer-stuck rules (`pg-connector-github-alerts.yaml:284` and
  `pg-connector-issue-jira-daemon-alerts.yaml:192`) need both the gate and
  `unless on() (max_over_time(example_host_busy[10m]) > 0)`.

## Checks

The checks are subcommands of `alert-contract-check`, in the existing tool and package. Each takes
`--config <json> [--root <dir>]`. The repo config uses the alert-contract key names:
`grafanaRuleFiles`, `prometheusRuleFiles` and `lokiRuleFiles`, plus `testRoots`, `monotonicAges`,
`causes`, `counterReplacements` and `waiverCeiling`. `sleep` runs H1 to H8 (H1-H8) together; H2-H4 share one engine; `x6` takes the
machine config. `--suggest --config <json>` prints the shape-inferred class per uid.

| Id  | Rejects                                                                                                                                                                                                                                                                                                                                                         | Codes                                                        | Runs in                    |
| --- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------ | -------------------------- |
| H1  | a missing or unknown `sleep_class`; a malformed waiver or an unknown kind; a stale waiver (the named check passes without it); a waiver count above `waiverCeiling`                                                                                                                                                                                             | H1-MISSING, H1-VALUE, H1-WAIVER, H1-STALE-WAIVER, H1-CEILING | repo; machine (no ceiling) |
| H2  | a class the shape table does not allow                                                                                                                                                                                                                                                                                                                          | H2-CLASS                                                     | repo                       |
| H3  | a Prometheus-datasource `staleness` or `rate` rule that is not gated (a host-load gate does not count); a gated rule with `noDataState: Alerting`                                                                                                                                                                                                               | H3-NO-GATE, H3-NODATA                                        | repo; machine              |
| H4  | a gate sized wrong for `for`, for E, or for coverage                                                                                                                                                                                                                                                                                                            | H4-GATE-FOR, H4-GATE-WINDOW, H4-GATE-COVERAGE                | repo                       |
| H5  | in any rule: the host_power full-wake comparison, `host_user_presence_state` in a gate, `count_over_time(up{job="prometheus"}[30m]) > 20`, or an instant `up{job="prometheus"} == 1`                                                                                                                                                                            | H5-REJECTED-GATE                                             | repo; machine              |
| H6  | a `persistent` rule that references `up{job="prometheus"}`, or has no bridge                                                                                                                                                                                                                                                                                    | H6-GATED, H6-NO-BRIDGE                                       | repo                       |
| H7  | per-repo `causes`: a non-`event` rule reads a metric matching a cause's pattern but lacks that cause's clause as a filter; per-repo `counterReplacements`: the old counter is read inside `increase()` or `rate()`                                                                                                                                              | H7-CAUSE, H7-COUNTER                                         | repo                       |
| H8  | a `staleness` or `rate` uid with no promtool case that has `alertname: <uid>`, `exp_alerts: []`, a gapped `up{job="prometheus"}` series and an `eval_time` inside the gap or within `for` + 5m after it; a G5- or GW-gated case with `interval` over 30s; a `persistent` uid with no case whose series has a gap of 7m or more followed by a firing expectation | H8-NO-SLEEP-CASE, H8-INTERVAL, H8-NO-GAP-CASE                | repo                       |
| X6  | H1 (no ceiling), H3 and H5 over every rule of the machine                                                                                                                                                                                                                                                                                                       | as above                                                     | machine                    |

The matching is on a parsed PromQL expression, not on text. The parser is pure Python in the same
package with no new dependency, and a syntax error is exit 2, because the existing C1 check and
`promtool` own syntax. Grafana rules are read with a reader that returns uid, title, `for`,
`noDataState`, `keepFiringFor` and annotations, plus the value: refId A's `model.expr`, folded with
the refId C threshold as `(<A>) <op> <param>`.

The checks reach a repo through the flake module `flakeModules.alert-host-sleep`
(`checks.<system>.alert-host-sleep`, options under `phillipgreenii.alertHostSleep`). It is separate
from `flakeModules.alert-contract`, so it needs no port record. The machine backstop X6 runs in
support-apps `alert-contract/lib.nix` `mkPrometheusRules`, beside X1. Only H1, H3 and H5 run there,
because the machine build runs the terminal repo's base, not each repo's locked base. A base change
that would make X6 reject a rule it accepted before ships only together with the fix for every repo.

## Test obligations

- Every `staleness` or `rate` rule uid has a promtool case with `alertname: <uid>`,
  `exp_alerts: []`, a gapped `up{job="prometheus"}` series, and an `eval_time` inside the gap or
  within `for` + 5m after it (H8-NO-SLEEP-CASE).
- A case for a G5- or GW-gated rule uses `interval` of 30s or less: at `interval: 1m` the gate can
  never reach 8 samples (H8-INTERVAL).
- A gated absence rule (an absence form such as `absent_over_time(` whose arm carries a G5, G60 or
  GW gate, recognised by the same parser as H3) needs three cases in place of the empty-input-fires
  case, checked by C8: no data at all with `exp_alerts: []` (C8-NO-DATA); `up{job="prometheus"}`
  awake at a 30s interval and none of the rule's own series with a non-empty `exp_alerts`
  (C8-NO-ABSENCE); both present with `exp_alerts: []` (C8-NO-PRESENT). An ungated absence rule keeps
  the empty-input-fires case, and so does a gated rule carrying an H3 `self-liveness` waiver (its
  waived arm fires on empty input by design; the same waiver parser decides). These are in addition to the H8 sleep case.
- Every `persistent` rule uid has a case whose series has a gap of 7m or more followed by a firing
  expectation (H8-NO-GAP-CASE).
- A repo's `causes` and `counterReplacements` hold per rule (H7-CAUSE, H7-COUNTER): a by-design
  pause, such as producer load backoff, is a filter on every non-`event` rule that reads a metric of
  that cause, and a replaced counter is never read inside `increase()` or `rate()`.

## monotonicAges

An age metric computed on a clock that does not run during sleep (an awake clock) does not grow
across a sleep, so the shape table's `_age_seconds` row must not apply to it. Each repo lists such
metrics once in `monotonicAges`, with the evidence in a comment, instead of waiving them per rule.
For example, pg-router's `pg_router_source_last_success_age_seconds` is listed (it is computed in
`pg-router/internal/metrics/metrics.go` around lines 1992 to 1999), while
`pg_router_listener_oldest_pending_age_seconds` is not, because its help text says it is measured
"from the event's own stamped time".

## The Loki gap

Rules with a Loki datasource are outside H3, H4, H6 and H8 by engine: no log-side gate exists. They
still need H1 (a `sleep_class`) and H5. The same X6 check is added to `mkLokiRules` once Loki rules
are native.

A Loki rule needs no Prometheus awake gate, because the class decides the gate, not the datasource:
an `event` rule takes none (a sleeping host writes no log lines, so its count falls to zero and
resolves, which the class accepts), and a `persistent` rule MUST NOT have one.

Ungated Grafana-managed Loki rules (each declares its `sleep_class`, none needs a gate):

| Rule uid                        | `sleep_class` | Why no gate                                     |
| ------------------------------- | ------------- | ----------------------------------------------- |
| `hermes-claude-login-lapsed`    | `event`       | counts error lines; no lines during sleep       |
| `hermes-matrix-sync-stopped`    | `event`       | counts error lines; no lines during sleep       |
| `matrix-conduit-errors`         | `event`       | counts error lines; no lines during sleep       |
| `hermes-matrix-init-incomplete` | `persistent`  | reads a 7d window of one result line (a bridge) |

Rules already ported to native Loki rules, which carry their `sleep_class` in the Loki rule file:
`pg-osx-notifier-silent` (`staleness`, `absent_over_time` over 5m) and
`pg-origin-guard-auth-unavailable` (`persistent`, a 2h `last_over_time` bridge). Update this list
when a Grafana-managed Loki rule is added or ported.

## Porting

When a Grafana rule file is ported to a native Prometheus rule file (the move described in
[alert-runbooks.md](alert-runbooks.md)):

- `sleep_class` and `sleep_waive` survive as ordinary annotations, and `keep_firing_for` is read as
  `keepFiringFor`.
- The file moves from `grafanaRuleFiles` to `prometheusRuleFiles` in the repo's config.
- A gate or bridge added during the port changes the rule's inputs, so C7 (pilot amendment 13 in
  [alert-runbooks.md](alert-runbooks.md), operator ruling `Phillip, 2026-12-08: "a+"`) lets the
  native case file add the awake `up{job="prometheus"}` series and run at a finer step, and lets a
  `persistent` rule add `keep_firing_for` of 15m or more. Rewrite each baseline case at the finer
  step (a linear `a+bxN` at half the step is `a+(b/2)x(2N)`); every other series MUST keep the
  baseline's values, and equivalence between sample points is approximate.
- The H4 sizing holds unchanged under native Prometheus evaluation; see
  [Sizing under native Prometheus evaluation](#sizing-under-native-prometheus-evaluation).

## Related

- [ADR 0047](adr/0047-alert-rules-declare-a-host-sleep-class.md): the decision (Proposed).
- [alert-runbooks.md](alert-runbooks.md): the rule contract and the contract checks, including the
  machine check X6 that runs H1, H3 and H5.
- [alert-severity.md](alert-severity.md): the closed set of `severity` levels every rule uses.
