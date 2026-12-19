# Alert rules, runbooks and inhibition

This page is the convention page for how an app defines alert rules, tests them, documents them
with a runbook and declares which host condition suppresses them, once alert evaluation moves from
Grafana-managed rules to Prometheus rule files (Loki rule files for log rules) and notification
moves to a standalone Prometheus Alertmanager. The decision is recorded in
[ADR 0046](adr/0046-alert-rules-as-prometheus-files-with-runbooks-and-inhibition.md). The
`severity` label vocabulary is NOT redefined here: it stays the closed set of
[alert-severity.md](alert-severity.md).

Contents: [Scope](#scope), [Architecture](#architecture), [Rule contract](#rule-contract),
[Log rules](#log-rules), [Inhibition](#inhibition),
[Alertmanager, Grafana wiring and cutover](#alertmanager-grafana-wiring-and-cutover),
[Consumers and issue identity](#consumers-and-issue-identity), [Runbooks](#runbooks),
[Contract checks](#contract-checks), [Per-app port checklist](#per-app-port-checklist),
[Phases](#phases), [Constraints](#constraints), [Pilot amendments](#pilot-amendments), [Spikes](#spikes), [Related](#related).

## Scope

This page covers every alert rule defined by an app or module in the workspace repos, whether it is
evaluated by Prometheus (PromQL) or by Loki's ruler (LogQL), and the Alertmanager that receives
their alerts. A repo that writes such a rule MUST follow it. The deployment repo supplies host
names, URLs and its own rules through options; this page names none of them.

In this page "the deployment repo" is the repo that assembles the machine configuration and
consumes every other repo. "Shared contract code" lives in this repo (`nix-repo-base`) because the
producing repos may not take each other as flake inputs.

## Architecture

The intent is that every alert keeps evaluating, a symptom whose cause is firing is suppressed (no
desktop notification) and recorded against the cause instead of being filed on its own, and every
alert has a runbook.

```mermaid
flowchart LR
  subgraph apps["each app / repo"]
    PR["Prometheus rule file\n(labels: rule_uid, severity,\ninhibited_by)"]
    LR["Loki rule file (LogQL)\n(same labels)"]
    RB["runbooks/*.md"]
  end
  LR --> LK["Loki ruler"]
  LK -->|"alerts"| AM
  LK -.->|"remote-write ALERTS (spike)"| P
  PR --> P["Prometheus\nrule_files + alerting\n(alert_relabel drops external labels)"]
  G["Grafana (transition only:\nunported rules)"] -->|"forwards"| AM
  P -->|"alerts"| AM["standalone Alertmanager\ninhibit_rules, routes"]
  AM -->|"webhook v4"| N["local alert notifier -> desktop"]
  AM -->|"/api/v2/alerts\n(active + suppressed)"| C["alertmanager backend\n+ pg-router-probe"]
  P -->|"ALERTS series (history)"| C
  C --> T["local alert triage"]
  RB --> IDX["build: runbook tree + index\n+ runbook_url injection"]
  IDX --> S["local runbook site"]
```

Anti-goals (failure even if the migration "works"):

- A symptom suppressed by a cause that is not its cause (this is why only the late cause rules are
  inhibition sources).
- A rule evaluated by BOTH Grafana and Prometheus at once.
- A ported rule that fires differently, or with different labels, than the Grafana rule it replaces.
- A tracker issue re-filed as a duplicate because an alert fingerprint changed.
- A runbook link that opens nothing, or the wrong runbook.
- An app ported before the contract has been proven on the pilot.

Non-goals: fixing host load or disk pressure themselves; memory pressure as an inhibition source
(its metrics are not trusted enough for tools to rely on); PagerDuty alerts (another backend in the
same fan-out, untouched).

## Rule contract

A Prometheus rule file looks like this.

```yaml
# packages/<app>/alerting/rules.yaml (Prometheus rule file)
groups:
  - name: <app>
    rules:
      - alert: <app>-tips-stale # MUST equal rule_uid
        expr: <promql>
        for: 10m
        labels:
          rule_uid: <app>-tips-stale # the old Grafana uid, unchanged
          severity: warning
          inhibited_by: "host-cpu-load-15m-critical"
        annotations:
          title: "<app> tips stale" # the old Grafana rule title
          summary: "..."
          description: "Short: what fired, first check."
          runbook_id: <app>/tips-stale
          sleep_class: staleness # a tips-stale rule is a wall-clock age (R8)
```

- **R1.** Every alerting rule MUST carry the `rule_uid` label (matching `^[a-z0-9-]{1,40}$`, unique
  across ALL registered files, Grafana and Prometheus) and the `severity` label, and the `title`,
  `summary`, `description` and `runbook_id` annotations. Its `alert:` name MUST equal its
  `rule_uid` (existing promtool baselines already name alerts by uid, so they keep working; the
  human title moves to the `title` annotation). It MUST NOT carry a hand-written `runbook_url`
  (enforced by C2). Each rule group's `interval:` MUST equal the interval of the Grafana group it
  replaces.
- **R2.** A ported rule MUST keep its Grafana uid as `rule_uid`. A new rule gets a new uid and MUST
  be listed in the repo's `new-rules` list (C6).
- **R3.** `inhibited_by` is optional. When present it MUST match
  `^[a-z0-9-]+(,[a-z0-9-]+)*$` (no spaces). Each entry MUST name a registered inhibition source
  (only X2 can enforce this, since sources are declared in other repos) and MUST appear in the
  runbook's "Possible causes".
- **R4.** A Grafana `noDataState: Alerting` MUST become an explicit absence form chosen so the
  alert's label set equals the Grafana one (for example `absent_over_time(...)` wrapped to drop
  selector labels), with a promtool test for the no-data case. A rule whose baseline query can
  never return no data (it ends in `or vector(0)`) never produced a no-data alert, so it is exempt:
  C7 requires no absence form and C8 no no-data case for it, and a port MUST NOT add an absence arm
  that changes behaviour. A Loki rule meets the no-data case through a positive fixture that
  selects zero lines (see [Log rules](#log-rules)).
  A GATED absence rule (an arm of the rule carries an accepted awake gate, G5, G60 or GW of
  [the host-sleep contract](alert-host-sleep.md)) cannot fire on empty input, because the gate
  empties the result. It MUST carry three promtool cases instead (operator ruling, Phillip,
  2026-12-17, verbatim: "i think we need to ensure that things work as expected if there are no
  data at all and when there is prometheus data and no metrics specific data and when both."):
  (1) no data at all, `input_series` empty, `exp_alerts` empty (C8-NO-DATA; the rule cannot tell
  sleep from a broken awake signal, the self-liveness guards cover that state); (2) the awake
  series `up{job="prometheus"}` present at a 30s interval with enough samples to satisfy the gate
  and none of the rule's own series, `exp_alerts` non-empty (C8-NO-ABSENCE); (3) the awake series
  and the rule's own series both present, `exp_alerts` empty (C8-NO-PRESENT). An ungated absence
  rule keeps the empty-input-fires case, and so does a gated rule whose absence form carries an H3
  `self-liveness` waiver (`sleep_waive`): its waived arm fires on empty input by design, so C8
  judges it as an ungated absence rule and requires the empty-input-fires case instead of the three.
- **R5.** A per-rule Grafana `execErrState: Error` MUST be replaced by two meta-rules: one on
  Prometheus' `prometheus_rule_evaluation_failures_total` by `rule_group` (owned by the Prometheus
  module) and one on the Loki ruler's evaluation-failure metric scraped from the Loki job (owned by
  the Loki module), so a log rule that errors at runtime still alerts.
- **R6.** The SAME change that registers the Prometheus rule MUST register a Grafana delete entry
  for the uid (the existing delete-file pattern; the launchd-health generator relies on its own
  reconciler instead).
- **R7.** Tests MUST run `promtool test rules` against the REAL rule file. Before porting, the
  app's Grafana rule YAML AND its existing test files MUST be copied unchanged to
  `alerting/grafana-baseline/`. Check C7 then requires:
  - every baseline test case present in the new tests with identical `input_series`, and
    `exp_alerts` equal after the documented mechanical mapping (add `rule_uid` and `title`; drop
    Grafana-only labels); Loki baseline fixtures MUST be carried over with identical log lines, and
    the harness result (firing or not) per fixture MUST equal the baseline's expectation;
    `promql_expr_test` cases on a `wrapped:<uid>` recording rule are rewritten mechanically onto
    that rule's `expr`, and the metric name `wrapped:<uid>` is removed from the labels of each
    baseline `exp_samples` entry before comparing (`wrapped:<uid>{a="b"}` compares as `{a="b"}`); a
    `wrapped:<uid>{matchers}` use in a `promql_expr_test` `expr` (a matcher cannot follow an
    expression) is rewritten to `((<expr>) and on(<labels>) group by (<labels>) ({matchers}))`, with
    `<labels>` the label names the matchers name;
    a baseline `alert_rule_test` entry at `eval_time` t with an empty `exp_alerts` is matched by a
    native entry with the same `alertname`, identical `input_series` and an empty `exp_alerts` at an
    `eval_time` t' with t <= t' <= t + the native rule's `keep_firing_for` (an absent
    `keep_firing_for` counts as 0), while a non-empty `exp_alerts` keeps the identical `eval_time`;
    the `title` is compared once per rule by the static field diff (the native `title` annotation
    equals the baseline `title`), so a native case need not repeat it; a native `exp_alerts` entry is
    compared on annotations only when it lists `exp_annotations`, and promtool then requires the
    FULL annotation set of the rule (`title`, `summary`, `description`, `runbook_id`); the host-sleep
    exceptions to "identical `input_series`" (a gap-free all-1 `up{job="prometheus"}` series and a
    finer interval with equal values at every baseline sample time) and the persistent
    `keep_firing_for` bridge of 15m or more are in pilot amendment 13;
  - a static field diff per uid between the baseline Grafana rule and the Prometheus rule: `for`,
    `keepFiringFor` to `keep_firing_for`, labels, severity, group interval, the `title` annotation,
    and `noDataState: Alerting` to an R4 form with a no-data test case;
  - every baseline uid on the repo's `ported` list or its `retired` list, so a dropped rule cannot
    pass silently.

  New cases MUST cover, per `rule_uid`: at least one firing and one not-firing case, no-data where
  R4 applies, and the log-rule cases below. Rules with no baseline tests get new tests. Baselines
  are removed in the final cleanup phase. Fields promtool cannot exercise (`keep_firing_for`,
  absence semantics) are covered by the static diff, not by tests.

- **R8.** Every alerting rule, Prometheus and Loki, MUST carry the annotation `sleep_class` with one
  of `staleness`, `rate`, `persistent` or `event`, and MAY carry one `sleep_waive` annotation.
  [alert-host-sleep.md](alert-host-sleep.md) defines the classes, the waiver kinds and the gate or
  bridge each class needs; this page does not restate them. H1 enforces R8, not C2.

Registration. `phillipgreenii.observability.prometheusRuleFiles` is a list of paths. This repo MUST export ONE options module declaring every option an app
module sets (`prometheusRuleFiles`, `lokiRuleFiles`, `alertRunbookDirs`,
`alertmanager.inhibitionSources`, and the existing `logSources` stub).
Sibling repos' evaluation tests MUST import it instead of writing inline stubs, and the repo that
owns the observability stack MUST import the same module rather than declaring the options again
(two declarations fail the machine build).

The module is exported as the path `darwinModules.alert-contract-options` (a path, not an import,
so the module system dedupes it). It declares the NEW options for real: `prometheusRuleFiles` and
`lokiRuleFiles` (list of path, default empty), `alertRunbookDirs` (attribute set of path, default
empty, keys matching `^[a-z0-9-]+$`), `alertmanager.inhibitionSources` (list of string, each
matching `^[a-z0-9-]{1,40}$`, default empty) and `runbookBaseUrl` (null or string, default null;
null means the observability repo falls back to the loopback address of the runbook site). The
EXISTING options (`logSources`, `metricsTargets`) stay declared for real by the
repo that owns the observability stack, so the shared module MUST NOT declare them. A second
export, `darwinModules.alert-contract-option-stubs`, imports the first and adds narrow stubs of
those existing options (`logSources` and `metricsTargets` as untyped attribute
sets, plus `enable` and `dashboardProviders`); a test that asserts the defaults of the typed
`logSources` or `metricsTargets` submodules declares them itself instead of importing the stubs. The
stubs are for standalone evaluation tests of sibling repos only, and a machine
build MUST NOT import it.

## Log rules

Log rules are evaluated by Loki's ruler and sent to the standalone Alertmanager. They are NOT
converted to Prometheus counters: counters do not reproduce `count_over_time` semantics (a lone
event in a 24 hour window would fire for about five minutes, `increase()` drops a new series' first
sample, and every collector restart resets its counters).

- Loki rule files use the same group and rule shape as Prometheus rule files, with a LogQL `expr`
  that folds the Grafana reduce and threshold steps into one comparison, for example
  `sum(count_over_time({service_name="pg-claude-code-recorder"} | json | event="shutdown_overrun" [24h])) > 0`.
- The [rule contract](#rule-contract) applies unchanged: `alert:` equals `rule_uid`, the same labels
  and annotations, `inhibited_by`, group `interval:` equal to the Grafana interval, and
  `for`/`keep_firing_for` carried over. Absence uses LogQL `absent_over_time`. A Loki rule that needs a no-data case gets it as a positive fixture that selects zero lines. A value rule stays a
  LogQL query.
- Registration: `phillipgreenii.observability.lokiRuleFiles` (list of paths), declared in the
  shared options module. The build MUST generate a store directory `<dir>/fake/rule-N.yaml` (`fake`
  is Loki's single-tenant id when authentication is off) and the Loki module MUST point
  `ruler.storage.local.directory` at it, so the build owns the exact rule set: a de-registered file
  stops evaluating at the next apply, with no runtime copy or cleanup. The `ruler:` block MUST also
  set `alertmanager_url` (the standalone Alertmanager), `alert_relabel_configs` matching
  Prometheus', and `external_url` (Loki leaves `generatorURL` empty without it, and consumers link
  from it).
- A template that generates one log rule per log source MUST point all of them at one runbook.
- Tests. Neither promtool nor `logcli` evaluates a LogQL metric query offline. A shared harness
  (owned by this repo) therefore cuts `sum(count_over_time(P [W]))` to its pipeline P, counts the
  fixture lines P selects, and compares with the threshold read from the folded `> N`, with
  per-shape variants for ratio, `unless`, `unwrap` and `absent_over_time`. C8 requires a firing and
  a not-firing fixture per log `rule_uid`; the static diff of C7 pins the selector, the window W,
  `for` and labels, which the line-count harness cannot see. A plain `sum(count_over_time(...))`
  rule whose window is shorter than its `for` MAY add time-aware fixtures
  `<rule_uid>.positive-<name>.jsonl` (must fire) and `<rule_uid>.negative-<name>.jsonl` (must stay
  quiet), for example a sub-minute burst; every line carries an RFC 3339 `time` field. The harness
  evaluates the comparison at each group `interval` over the lines in `(t - window, t]` and applies
  the rule's `for`: the rule fires only when the comparison holds for `for` from its first true
  instant. The plain `positive`/`negative` fixtures keep the whole-file line count. Whole-expression evaluation against a
  throwaway Loki with pushed fixtures MAY exist as an opt-in check. Syntax is checked with
  `lokitool rules check` and `lokitool rules lint`.
- History. The ruler remote-writes its alert state to Prometheus so log-rule episodes come from the
  same `ALERTS` query (a spike, see [Spikes](#spikes)). If it does not, each log rule MUST become a
  Loki RECORDING rule named `log_rule:<rule_uid with - replaced by _>` with a `rule_uid` label
  (the exact LogQL, remote-written each minute, `or vector(0)` to stay continuous) plus a
  Prometheus alert on the recorded series. The fallback applies automatically when `ALERTS` is not
  remote-written.

## Inhibition

- Inhibition sources are declared by the module that owns the cause rule:
  `phillipgreenii.observability.alertmanager.inhibitionSources = [ "host-disk-low" ];`. The initial
  set (operator ruling) is `host-disk-low` and `host-cpu-load-15m-critical`. Early-warning rules
  MUST NOT be sources. Inhibition names direct rule uids, not cause classes.
- The Alertmanager module MUST generate one static inhibit rule per source.

```yaml
inhibit_rules:
  - source_matchers: ['rule_uid="host-disk-low"']
    target_matchers: ['inhibited_by=~"(.*,)?host-disk-low(,.*)?"']
```

- While a source fires, every alert naming it is `suppressed`, with `status.inhibitedBy` holding
  the source alerts' Alertmanager FINGERPRINTS (not uids); consumers resolve them to `rule_uid`
  through the same alert list. When the source resolves, the symptom becomes active again.
- Race. The sources are the LATE rules, so a symptom often fires and gets a tracker issue before
  its cause fires. Triage MUST handle both orders (see
  [Consumers and issue identity](#consumers-and-issue-identity)).
- promtool cannot test inhibition. The Alertmanager module MUST carry one end-to-end inhibition test
  against a real Alertmanager (post a source and a target, read `inhibitedBy`). It spans a daemon,
  so it is an opt-in `integration-checks` attribute, NOT a member of `checks` and not in the unit
  gate. The generated config's routes are unit-tested with `amtool config routes test`.

## Alertmanager, Grafana wiring and cutover

The move is two steps, so nothing changes for today's consumers until they are ready.

```mermaid
flowchart LR
  S0["Today: Grafana evaluates and notifies"] --> S1
  S1["Parallel run: standalone Alertmanager up,\nnull receiver, Grafana forwards to both"] --> S2
  S2["Cutover: standalone Alertmanager notifies,\nembedded Alertmanager muted, consumers flipped"]
```

Parallel run:

- An Alertmanager launchd agent on 127.0.0.1:9093, its config generated from options: routes,
  `inhibit_rules`, and a NULL receiver only.
- Prometheus gets `rule_files` (the build's injected copies, with `runbook_url`, of the files
  registered in `prometheusRuleFiles`; C1 runs on the registered source files, X4 on the injected
  copies; the Loki directory is built from injected copies the same way), `alerting.alertmanagers`,
  and `alert_relabel_configs` dropping every `external_labels` key, so alerts in Alertmanager and
  the `ALERTS` series carry the same labels. The R5 meta-rule is loaded.
- Grafana gets an Alertmanager datasource (implementation `prometheus`) with
  `handleGrafanaManagedAlerts: true`, forwarding to both its embedded and the standalone
  Alertmanager. The embedded one keeps notifying; the standalone one notifies nothing.
- A spike establishes which labels Grafana forwards (`__alert_rule_uid__`, `grafana_folder`). If no
  rule uid arrives, the cutover adds a `rule_uid` label to every Grafana rule at provisioning time.

Cutover, after the consumers can read the standalone Alertmanager:

- The standalone Alertmanager's receiver becomes the local alert notifier (a webhook v4 receiver),
  and its routes MUST reproduce today's policy (`group_by [alertname]` plus 10s/1m/4h;
  `severity!="critical"` to the null receiver).
- Grafana's embedded Alertmanager stops notifying: a catch-all child route with an `always` mute
  timing (mute timings are not allowed on the default policy).
- Consumers switch to the `alertmanager` backend (a configuration flip, already tested).
- Any Grafana `rule_uid` label rewrite from the spike lands here, after the normalized fingerprint
  that excludes it is live.
- After apply, verify sleep and wake resolve-and-re-fire behaviour.

## Consumers and issue identity

- A new `alertmanager` backend for the connector reads `list` from the standalone `/api/v2/alerts`
  including suppressed alerts, with state and `inhibitedBy` resolved to cause `rule_uid`s in
  extensions. `history` comes from ONE Prometheus instant query returning the raw range vector
  `ALERTS{alertstate="firing"}[7d]` (a 7 day range query at a 30 second step would exceed
  Prometheus' 11,000 points per series limit); episodes are contiguous runs, merging gaps shorter
  than a set tolerance so a sleep gap does not split an episode. History can be shorter than 7 days
  when the storage size cap bites.
- After the cutover, current alerts MUST come ONLY from the `alertmanager` backend (it sees
  forwarded Grafana alerts too); the Grafana backend's alert `list` is disabled. History comes from
  the Grafana backend for unported rules and from `ALERTS` for ported rules, disjoint by `rule_uid`.
- Normalized fingerprint: `<rule_uid>|<sorted k=v of labels minus: __*__, alertname, grafana_folder,
rule_uid, inhibited_by, escalation, datasource_uid, ref_id, and every Prometheus external_labels
key>`. (`escalation` is excluded because `pg-router-probe` already strips it while triage keeps
  it.) The excluded set also contains the emitter build and instrumentation labels the probe already
  strips from stored fingerprints (`process_runtime_version`, `process_runtime_name`,
  `process_runtime_description`, `service_version`, `otel_scope_name`, `otel_scope_version`,
  `telemetry_sdk_name`, `telemetry_sdk_version`, `telemetry_sdk_language`), so an issue filed by the
  probe before the cutover still matches. The format is `<rule_uid>|` followed by the kept
  `k=v` pairs sorted by key and joined with `,`, with no escaping of values (a value containing a
  comma is handled by the golden vectors). `rule_uid` comes from the `rule_uid` label, falling back
  to `__alert_rule_uid__`. One GOLDEN test-vector file (inputs to expected fingerprint, and the
  excluded label set), owned by the repo that owns the connector, MUST be run by every
  implementation (the Go suite and the deployment repo's triage tests), so the implementations
  cannot drift. It lives at `packages/pg-connector/testdata/alert-fingerprint-vectors.json` in that
  repo.
- Match-time normalization, no migration. Both consumers MUST compare `normalize(stored)` (primary
  and every alias) against `normalize(live)`, and MUST write the normalized form on new issues. An
  issue filed at any point before or after the cutover matches from either source, so there is no
  migration window to get wrong. `normalize` MUST be idempotent on an already-normalized value
  (covered by the golden vectors).
- Triage:
  - a suppressed candidate with no issue gets a `caused-by` edge to the cause's issue plus a
    comment, and NO issue of its own; if the cause has no issue yet, triage files or finds it first
    in the same run (cause before symptoms), then adds the edge; it MUST NOT file the symptom's own
    issue;
  - a symptom that ALREADY has an issue and becomes suppressed gets the `caused-by` edge and one
    comment; the issue stays open and closes on its own resolution;
  - the edge writer MUST skip an existing edge and comment only when it adds one;
  - the menu-bar indicator and the desk attention feed MUST recognise the new source name.
- `pg-router-probe` reads the standalone Alertmanager, takes identity from `rule_uid`, and files
  escalations for `active` alerts only; `suppressed` is skipped explicitly and its cause logged,
  with a test. The `__values__` annotation and Grafana dashboard URL are replaced (values from the
  rule's annotations, link from `generatorURL`).
- The local alert notifier needs no code change (it reads only standard webhook v4 fields); the
  pilot confirms the notification id and link.

## Runbooks

- Location: `<rule dir>/runbooks/<name>.md`. `runbook_id` is `<app>/<name>` and resolves to that
  file through the registered directory. There is no frontmatter: the rule's `runbook_id` is the
  only link, and the index (uid to runbook) is derived from the rules. One runbook MAY serve
  several rules; a template points all its generated rules at one runbook.
- Required sections, in this order:

```markdown
## What it means

## Where to check

## Possible causes

- host-cpu-load-15m-critical: <how host load produces this alert; how to tell it apart>
- <the alert's own failure modes>

## Not caused by (optional)

## Resolution
```

- Registration: `phillipgreenii.observability.alertRunbookDirs` is an attribute set
  `{ <app> = path; }`, per repo. The key supplies the `<app>` half of `runbook_id` (a store path
  loses the directory's name); two repos registering the same app key MUST fail X5.
- A build step (a derivation in the repo that owns the observability stack) MUST aggregate every
  registered directory and:
  - render each runbook to HTML at `<runbook_id>.html` (the Markdown source kept beside it),
    rewriting relative `.md` links between runbooks to `.html` and FAILING on a link that resolves
    to nothing in the tree;
  - GENERATE index pages: a top index listing every app, one index per app listing its runbooks,
    and a by-alert table (each `rule_uid` to its runbook, severity, `inhibited_by`, engine), all
    derived from the registered rules, so a rule without a runbook shows as undocumented;
  - write `runbook-index.json` (the same data, for triage and research tooling);
  - install the result at a stable path.
- The build MUST inject `runbook_url = <runbookBaseUrl>/<runbook_id>.html` into the provisioned
  copy of each rule, so the link shows in Alertmanager, Grafana and notifications.
- Serving: a minimal static-file server launchd agent over that path, on a port allocated with the
  other observability defaults. `runbookBaseUrl` MUST be set by the deployment repo, which also
  registers the site with its local proxy. Nothing renders at request time.

## Contract checks

Every producing repo runs these over what it registers. They are exported from this repo as a flake
module plus option stubs. The flake module has no `enable` option: importing
`flakeModules.alert-contract` turns the checks on and generates them for every system, and a repo
sets only `phillipgreenii.alertContract.*` values (rule files, `portRecord`, `baselineDir`,
`logSourceNames`, `templates`).

Which files a repo registers. `grafanaRuleFiles` lists only plain files in the source tree, because
a native check reads a path; a Grafana rule file rendered by Nix cannot be listed, so C6-DOUBLE
cannot see a rendered Grafana uid that is also ported, and X1 is the guard for those. A repo
registers in `prometheusRuleFiles` and `lokiRuleFiles` only files that satisfy C6 and C8, that is
files whose rules are on `ported` or `new-rules` and that have a `tests/` directory. Every native
rule file a repo owns, the R5 meta-rules included, MUST be registered this way, so a broken rule is
found at repo level; X4 still checks in the machine build that the meta-rules are present. A rule file whose threshold or window comes from a
module option MUST stay configurable per machine: the repo registers it in
`phillipgreenii.alertContract.renderedRuleSets.<name>` with `text` (a function from `pkgs` to the
rule YAML, rendered from the option values or defaults the repo's checks run over), `engine` and
`tests` (the committed tests directory). The flake module renders it inside a build derivation,
copies `tests` beside it and runs C1 to C8 over it exactly as over a registered source file. A
machine's own values are rendered in the machine build, where X1 to X5 check them.

| Check | Requirement                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| ----- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| C1    | `promtool check rules` on every registered Prometheus rule file; `lokitool rules check` and `lokitool rules lint` on every registered Loki rule file.                                                                                                                                                                                                                                                                                                                          |
| C2    | R1 and R3 formats (including no hand-written `runbook_url`); `rule_uid` unique within the repo.                                                                                                                                                                                                                                                                                                                                                                                |
| C3    | Every `runbook_id` resolves to a file in the repo's registered directories with the required headings; every `inhibited_by` uid appears in that runbook's "Possible causes".                                                                                                                                                                                                                                                                                                   |
| C4    | Every rule without a runbook is on the repo's undocumented list; the list only shrinks (Ratchet); an entry MAY name a template, covering all its generated rules.                                                                                                                                                                                                                                                                                                              |
| C5    | Every Loki rule's `service_name` selector names a log source registered in the repo.                                                                                                                                                                                                                                                                                                                                                                                           |
| C6    | Port record: every uid on the repo's `ported` list is a Prometheus or Loki `rule_uid` AND has a Grafana delete entry (the launchd-health generator is exempt); every Prometheus or Loki `rule_uid` is on `ported` or `new-rules`; no uid is both a Grafana rule and a ported rule.                                                                                                                                                                                             |
| C7    | Baseline equivalence and static field diff (R7).                                                                                                                                                                                                                                                                                                                                                                                                                               |
| C8    | `promtool test rules` (and the shared log-rule harness) actually RUN over every registered file's tests, and every `rule_uid` has at least one non-empty and one empty `exp_alerts` (log rules: a firing and a not-firing fixture), plus the no-data cases where they apply (R4: for a gated absence rule the three cases C8-NO-DATA, C8-NO-ABSENCE and C8-NO-PRESENT, except one with an H3 self-liveness waiver, which keeps the empty-input-fires case). C1 is syntax only. |

Port record. Each producing repo keeps ONE JSON file, `alerting/port-record.json`, with the keys
`ported`, `new-rules`, `retired` and `undocumented`. `ported`, `new-rules` and `retired` are arrays
whose entries are either a `rule_uid` string or a TEMPLATE object `{"template": "<name>"}`; a
`retired` entry is an object `{"uid": "<uid>", "reason": "<one line>"}` (or a template object) and
MUST also have a Grafana delete entry, as `ported` does. `undocumented` is an OBJECT
`{"ceiling": <integer>, "entries": [<uid string or template object>, ...]}`: C4 fails when
`entries` is longer than `ceiling` or names a rule that already has a runbook, so the list only
shrinks and raising `ceiling` shows in review. C6 finds Grafana delete entries as the
`deleteRules[].uid` values of the repo's registered Grafana delete files. A rule retired BEFORE its
app's port (a delete entry whose uid never appears in the baseline) stays only in the delete file:
it has no port-record entry and no check reads it.

Grafana rule YAML of a ported uid. In the SAME change that ports a rule, its definition MUST be
removed from the registered Grafana rule file (a file left with no rules MUST be deleted and
dropped from the registration), a `deleteRules` entry for the uid MUST be added to a registered
delete-only file, and the original definition lives only in the unregistered baseline copy (R7).
No uid is therefore ever both a registered Grafana rule and a ported rule.

Generated rule sets (launchd-health, logsource-health, mysql-probe, and any template whose uids are
hashed per instance from machine configuration): `ported`, `new-rules`, `retired`, C7 and C8 MUST
accept a TEMPLATE entry in place of uids, as C4 does. The template's checks run over a fixed set
of fixture instances the template's own tests define, so a per-repo check never needs machine
configuration. A TEMPLATE entry on `ported` is satisfied when the template emits one Grafana delete
entry per generated uid (checked over the same fixture instances); launchd-health stays exempt
because of its reconciler. The machine build (X1) checks the real hashed uids.

Machine build checks run across repos, in the alerting derivation of the repo that owns the
observability stack.

| Check | Requirement                                                                                                                                                                                                    |
| ----- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| X1    | `rule_uid` unique across all repos and both engines.                                                                                                                                                           |
| X2    | Every `inhibited_by` entry is a registered inhibition source; every source is a registered `rule_uid`.                                                                                                         |
| X3    | Every `runbook_id` resolves in the aggregated tree.                                                                                                                                                            |
| X4    | `amtool check-config` and route tests on the generated Alertmanager config; the generated Loki ruler config and rule directory load cleanly; the generated Prometheus rule set contains the two R5 meta-rules. |
| X5    | `alertRunbookDirs` app keys are unique across repos.                                                                                                                                                           |
| X6    | H1 (no ceiling), H3 and H5 of [alert-host-sleep.md](alert-host-sleep.md) over every rule of the machine, in support-apps `alert-contract/lib.nix` `mkPrometheusRules` beside X1.                               |

Every check MUST have a negative fixture (an input the check rejects).

Cross-package rule readers. Several packages read ANOTHER package's Grafana rule YAML or code (router
handler contract tests reading the router's `alerts.yaml`, desk tests reading the probe's source and
parsing `data[].model.expr` to catch rules on metrics nothing emits, and signals-registration flake
checks). These MUST move onto one shared rule reader that understands both formats, and a port MUST
neither break nor delete them. A Go module that other modules depend on MAY read a native rule file
line by line without the shared reader, where adding the reader would force a `replace` and a
vendored-hash update on every dependent module; the shared reader stays the default.

## Per-app port checklist

Porting an app is a Template Method over these steps; the pilot proves the checklist and amends it.
An app's port is complete only when every item holds:

1. The baseline is copied first (R7), unchanged.
2. A native rule file is registered, with R1 to R5 and R8 satisfied.
3. Grafana delete entries are registered (R6) and the uids are on `ported`.
4. Log rules are on the Loki ruler.
5. `inhibited_by` is set wherever the runbook lists a host cause.
6. Tests satisfy R7 and C8.
7. A runbook exists for every rule (the undocumented list shrinks).
8. App docs are updated.
9. Repo checks C1 to C8 are green, and the cross-package readers named for the app are still green.
   The readers are the router-handler alert contract tests (`alert_contract_test.go` of the
   ccpool and command handlers, reading the router's rule file), the desk `alertrules` tests and
   alert catalog test (parsing `data[].model.expr`), and the signals-registration flake checks
   (`registeredRuleUIDs`) in the agent-support repo. Each Phase 2 bead names the readers that
   depend on its app.
10. A post-apply verification reads Prometheus `/api/v1/rules` AND the Loki ruler's
    `/prometheus/api/v1/rules`: every ported rule is loaded with its `rule_uid` and a
    `runbook_url`, and no ported uid remains in Grafana's rule list.

### Where the record lives and how the checks read it

- `alerting/port-record.json` at the repo root holds the `ported`, `new-rules`, `retired` and
  `undocumented` lists in the format above and is passed to the checks as `portRecord`.
- The registered Grafana files split into `grafanaRuleFiles` (files with groups) and
  `grafanaDeleteFiles` (files with `deleteRules`); a file is in exactly one. C6 reads delete
  entries from the delete files only, C7 reads the baseline only.
- The baseline lives in `alerting/grafana-baseline/<app>/` as `rules/` (the original rule files)
  and `rule-tests/` (the original `*.test.yaml` files and the `loki/` fixture directory).
- A registered runbook directory is the directory that holds `<name>.md`, so `runbook_id`
  `<app>/<name>` resolves to `<dir>/<name>.md`.
- Native rule tests sit at `<rule file dir>/tests/*.test.yaml`, Loki fixtures at
  `<rule file dir>/tests/loki/<uid>.positive.jsonl` and `.negative.jsonl` (ratio rules use
  `negative-ratio` and `negative-volume`, `unless` rules add `suppress`).
- C7 maps a baseline expectation onto the native one by adding `rule_uid` to `exp_labels` and the
  rule title to `exp_annotations`, and by dropping `grafana_folder`, `datasource_uid`, `ref_id` and
  every `__*__` label; `inhibited_by` is ignored on the native side because only native rules carry
  it. Native annotations may add to the mapped ones.
- Each check is run as `alert-contract-check <id> --config <file>` (package
  `alert-contract-check`) through the flake module `flakeModules.alert-contract`, whose options
  are `phillipgreenii.alertContract.*`. A template entry's optional `engine = "loki"` marks its
  rule files as Loki rule files. The options module `darwinModules.alert-contract-options` and
  the stub export `darwinModules.alert-contract-option-stubs` are described under the rule
  contract.

## Phases

```mermaid
flowchart TD
  A["Contract: this page, ADR, checks C1-C8, options module (this repo)"] --> C
  A --> AS1
  A --> K
  C["Observability repo: import options, X1-X3, X4 framework, runbook aggregation"] --> B
  B["Alertmanager parallel run, Prometheus alerting, Grafana forwarding"] --> J
  B --> D["Loki ruler to the standalone Alertmanager"]
  D --> J
  C --> E["Runbook site and proxy registration"]
  K["Shared rule reader for cross-package tests"] --> PIL
  AS1["Connector alertmanager backend, probe, golden vectors"] --> ZR1
  AS1 --> J
  ZR1["Triage on the alertmanager backend, match-time normalization"] --> J
  J["CUTOVER"] --> PIL
  D --> PIL
  E --> PIL
  PIL["PILOT with the operator: host metrics (causes) + one pilot app (symptoms)"] --> RL
  RL["relock consumers on the amended contract"] --> APPS
  APPS["Phase 2: one held change per app, blocked by the pilot"] --> F1["Triage skill up to date"]
  APPS --> F2["Cleanup, ordered per repo"]
```

Each arrow that crosses repos implies a relock of the consumer before the next step starts.

- Phase 1 builds the contract and the infrastructure and ends with a PILOT worked WITH the
  operator: it ports the host metrics rules (both inhibition sources, the disk math rules, the
  inline CPU rules) and the `pg-claude-code-recorder` rules (19 Prometheus and 2 Loki rules, 3
  no-data rules, a disk-space symptom), with runbooks, amends this page and the checks with what did
  not fit, and closes only when the operator says the contract fits.
- Phase 2 is one HELD work item per app, blocked by the pilot and created after consumers are
  relocked on the amended contract; each one's acceptance criteria are the
  [per-app checklist](#per-app-port-checklist). Large rule sets MAY split by rule group.
- Phase 3, after every Phase 2 item closes: update the triage skill (drop the Grafana backend,
  refresh docs, let research tooling read runbooks through the index), then clean up in an order
  that breaks no repo. Consumer repos drop their Grafana rule-file registrations, files, baselines,
  refId-wrapping and `logcli` test scripts; then the observability repo removes the Grafana rule-file option,
  the Grafana alerting provisioning and validator modes, the launchd-health reconciler and the
  embedded-Alertmanager mute; then this repo drops the Grafana rule-file stub; then the connector
  repo removes the Grafana alert backend. Relock between steps.

Order MUST be respected: no app is ported before the pilot has closed.

## Constraints

- Public repos MUST carry no employer-specific details; the deployment repo supplies them.
- No import from derivation: rule YAML is read and rewritten inside build derivations only.
- `rule_uid` MUST be at most 40 bytes. Issue identity is carried by match-time normalization of the
  stored primary and alias fingerprints; no alias migration is performed.
- Load, soak and daemon-spanning tests MUST sit behind opt-in checks, not the unit gate (the
  integration-checks rule of [ADR 0024](adr/0024-build-tagged-suites-need-their-own-check.md)).
- This page uses RFC 2119 language and mermaid diagrams.

## Pilot amendments

Each line below turns one finding of the two pilot ports (hostmetrics and
pg-claude-code-recorder) into an amendment of this page, the options module, the checks or the
harness. R8 is written directly from the operator's ruling and is not a numbered line.

1. C7 / R7 mechanical mapping: the metric name `wrapped:<uid>` is removed from the labels of each
   baseline `exp_samples` entry before comparing (landed by the separate C7 case-mapping change and
   named in the R7 bullet).
2. C7 / R7 `keep_firing_for`: a baseline empty `exp_alerts` at `eval_time` t is matched by a native
   empty `exp_alerts` at any t' with t <= t' <= t + `keep_firing_for` (landed by the separate C7
   case-mapping change and named in the R7 bullet).
3. R1 / S1 thresholds that are module options: a rule whose threshold or window comes from a module
   option stays configurable per machine (operator ruling, Phillip, 2026-12-07: "we should support
   parameters because on different machines, different values for different rules would be
   needed"). The repo registers it in `phillipgreenii.alertContract.renderedRuleSets.<name>`
   (`engine`, `text`, `tests`) instead of `prometheusRuleFiles` or `lokiRuleFiles`; the flake module
   renders `text` in a build derivation beside a copy of the committed `tests` directory and runs
   C1 to C8 over that store path (candidate b; the `templates` option, candidate a, was rejected
   because it needs a per-instance fixture list and does not give a plain rule file its own
   tests). The pin-with-assertion rule is dropped. Negative fixture:
   `alert-contract-negative-rendered-threshold`.
4. C7 annotations: C7 compares the `title` once per rule through the static field diff
   (`C7-FIELD-DIFF`, new negative fixture `c7-field-diff-title`) and no longer demands it in every
   case; it compares `exp_annotations` only when the native case lists them (R7).
5. S5 `phillipgreenii.alertContract.enable`: not an option and not added; importing
   `flakeModules.alert-contract` is what turns the checks on (page text under "Contract checks").
6. S1 `grafanaRuleFiles` / C6: `grafanaRuleFiles` lists only plain files; X1 guards rendered Grafana
   rules (page text under "Contract checks").
7. S5 which rule files a repo registers (C6, C8): every native rule file a repo owns, the R5
   meta-rules included, MUST be registered at repo level (`prometheusRuleFiles` / `lokiRuleFiles`,
   or `renderedRuleSets` when option-driven) with a `tests/` directory and an entry on `ported` or
   `new-rules`, so C1 to C8 run over it; X4's meta-rule presence check stays as a machine-level
   guard (page text under "Contract checks"). Operator ruling (Phillip, 2026-12-08, interactive
   session, verbatim): "we need to be able to identify broken rules at the repo level."
8. R4 / C7 / C8-NO-DATA: a rule whose baseline query ends in `or vector(0)` is exempt from the
   absence form and the no-data case (R4; `never_empty` in the tool; new good-fixture rule
   `good-heartbeat` and negative fixture `c7-field-diff-nodata`).
9. Packet 14 objective (counts): not amended: the "3 no-data rules" count is in the design and the
   phase table, which are outside this repository (the recorder has 2 rules with `noDataState:
Alerting`).
10. U1 / G1 stub export: `darwinModules.alert-contract-option-stubs` also declares `enable` and
    `dashboardProviders`; the typed submodules of `logSources` and `metricsTargets` are NOT
    exported, because they are declared by the observability stack in another repository and a
    copy here would drift, so a test asserting their defaults declares them itself (stubs
    evaluation test extended).
11. Y2 Go readers: the page allows a line-by-line read where the shared reader would force a
    `replace` on every dependent module (page text under "Cross-package rule readers"); no
    dependency-free reader package is added here.
12. C6 / S1 retired list: a rule retired before its app's port stays only in the delete file, with no
    port-record entry (page text under "Port record"); no `legacy-deletes` key is added.
13. C7 / R7 host-sleep gates and bridges (operator rulings, `Phillip, 2026-12-08: "a+"` and
    `Phillip, 2026-12-09: "proceed"` on option A, exactly the two exceptions below, retiring C7 and
    dropping uids from the port record both rejected): a native
    twin of a baseline case MAY (a) add the awake series `up{job="prometheus"}` to
    `input_series`, only when its value is 1 at every sample with no gap over the whole case (a
    gap, a blank, a stale marker or a 0 makes it an extra series and the case fails with
    C7-CASE-MISSING), (b) run at a finer `interval` than the baseline
    case when the baseline interval is a whole multiple of it (the factor f), and a rule declaring
    `sleep_class: persistent` MAY carry `keep_firing_for` of 15m or more where the baseline has a
    shorter one (the H6 bridge). The twin's other series MUST still equal the baseline's. At factor
    f a baseline series is read on the twin's grid: a held value or a blank (`_`, `_xN`, `stale`)
    is repeated f times, and a linear `a+bxN` becomes the series `a+(b/f)x(fN)`; a twin that
    writes those values passes. Equivalence between sample points is therefore approximate. What
    C7 still guarantees: title, `for`, labels, group interval, absence arm, every baseline case
    present with equal non-`up` values at the baseline's own sample times, and equal
    `exp_alerts` at the same `eval_time`. What it no longer proves: (1) that the gate's own form and size
    are right (the sleep checks H3 and H4 judge them; C7 only requires the awake series to be
    gap-free and all 1); (2) that a baseline read at a finer step behaves the same between samples: the
    reading is exact for a plain gauge read of a held or linear series at the baseline's own sample
    times, and approximate for `sum_over_time`, `count_over_time` and rate-like windows over a
    resampled series, and the tail after a linear series' last sample is not represented; (3) that a
    persistent rule's baseline quiet case is quiet at the same time: the native quiet case may be
    satisfied up to the `keep_firing_for` bridge (15m or more) later. Negative fixtures:
    `c7-gate-series-changed`, `c7-gate-up-gap`, `c7-gate-up-zero`, `c7-bridge-wrong-class`,
    `c7-bridge-under-15m`, `c7-linear-resample-differs`; positive fixture
    `alert-contract-good-c7-sleep`.

Operator confirmed: 2026-12-10, "i approve"

This line closes the pilot. A Phase 2 port MUST NOT start until it is on the primary branch; the
pilot ports built against this repo's working tree before it.

## Spikes

These are facts a Phase 1 step verifies, not decisions:

- Which labels Grafana forwards to an external Alertmanager.
- Whether the embedded Alertmanager's catch-all muted child route fully silences it.
- Whether adding a `caused-by` edge to the tracker is idempotent for an existing edge.
- Whether Loki's ruler remote-writes its alert state (`ALERTS`) to Prometheus; otherwise the
  recording-rule fallback applies automatically and the pilot confirms it.

## Related

- [ADR 0046](adr/0046-alert-rules-as-prometheus-files-with-runbooks-and-inhibition.md): the decision
  and its approval record.
- [alert-host-sleep.md](alert-host-sleep.md): the `sleep_class` annotation and the host-sleep checks
  (H1 to H8, X6).
- [alert-severity.md](alert-severity.md): the closed set of `severity` levels every rule uses.
- [ADR 0024](adr/0024-build-tagged-suites-need-their-own-check.md): why integration suites sit
  outside `checks`.
