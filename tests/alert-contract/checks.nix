# Checks of the alert contract itself: one negative-fixture check per contract check id, the log-rule
# harness negative fixtures and self-test, and the evaluation tests of the exported option modules.
{
  pkgs,
  lib,
  tool,
  self,
}:
let
  negDir = ./negative;
  # Doc-code check: every H<n>-<NAME> code in the tool source must appear on the convention page.
  toolSrc = ../../modules/alert-contract-check;
  hostSleepPage = ../../docs/alert-host-sleep.md;
  docCodesScript = ''
    codes=$(cat "$TOOL_SRC"/*.py | grep -oE 'H[0-9]-[A-Z-]+' | sort -u)
    [ -n "$codes" ] || { echo "no H-codes found in the tool source" >&2; exit 2; }
    rc=0
    for c in $codes; do
      grep -qF -- "$c" "$PAGE" || { echo "code $c is missing from the page" >&2; rc=1; }
    done
    exit $rc
  '';
  runNegative =
    {
      name,
      patterns,
      runner,
    }:
    pkgs.runCommand "alert-contract-negative-${name}" { nativeBuildInputs = [ tool ]; } ''
      found=0
      for d in ${lib.concatMapStringsSep " " (x: "${negDir}/${x}") patterns}; do
        [ -d "$d" ] || continue
        found=$((found + 1))
        want=$(cat "$d/expect.txt")
        set +e
        err=$(${runner}) 2>&1
        rc=$?
        set -e
        if [ "$rc" -ne 1 ] || ! printf '%s\n' "$err" | grep -q "^$want"; then
          echo "negative fixture $d: want exit 1 and a line starting $want, got exit $rc:" >&2
          printf '%s\n' "$err" >&2
          exit 1
        fi
      done
      [ "$found" -gt 0 ] || { echo "no negative fixture for ${name}" >&2; exit 1; }
      touch $out
    '';
  perId =
    id:
    runNegative {
      name = id;
      patterns = [
        id
        "${id}-*"
      ];
      runner = ''alert-contract-check ${id} --config "$d/config.json" --root "$d" 2>&1 >/dev/null'';
    };
  ids = [
    "c1"
    "c2"
    "c3"
    "c4"
    "c5"
    "c6"
    "c7"
    "c8"
    "x1"
    "x2"
    "x3"
    "x5"
    "h1"
    "h2"
    "h3"
    "h4"
    "h5"
    "h6"
    "h7"
    "h8"
    "x6"
  ];
  # The gated rules of good-sleep/grafana.yaml, each with its gate removed in negative/h3-ungated.
  ungatedUids = map (n: "ungated-${n}") [
    "consumer-stuck"
    "keep-awake"
    "daemon-down"
    "janitor-stale"
    "settle-failing"
    "hydrate-dead-man"
    "tips-stale"
  ];

  evalWith =
    modules:
    lib.evalModules {
      specialArgs = { inherit pkgs; };
      inherit modules;
    };
  stubs = self.darwinModules.alert-contract-option-stubs;
  stubsEval = evalWith [
    stubs
    {
      config.phillipgreenii.observability = {
        alertRuleFiles = [ ./good/alerting/good-delete.yaml ];
        enable = true;
        dashboardProviders.x = { };
        logSources.x = { };
        metricsTargets.x.port = 1;
        prometheusRuleFiles = [ ./good/rules/prom/rules.yaml ];
        alertRunbookDirs.good = ./good/rules/prom/runbooks;
        alertmanager.inhibitionSources = [ "good-cpu-high" ];
        runbookBaseUrl = "http://runbooks.example";
      };
    }
  ];
  mkHostSleepConfig = self.lib.mkAlertHostSleepConfig { inherit lib; };
  system = pkgs.stdenv.hostPlatform.system;
  # A consumer of flakeModules.alert-host-sleep, evaluated with flake-parts over the good fixture.
  hostSleepConsumer = self.inputs.flake-parts.lib.mkFlake { inputs = { }; } {
    imports = [
      self.flakeModules.alert-host-sleep
      {
        perSystem = {
          _module.args.pkgs = pkgs;
        };
        phillipgreenii.alertHostSleep = {
          repo = "consumer-fixture";
          grafanaRuleFiles = [ ./good-sleep/grafana.yaml ];
          testRoots = [ ./good-sleep/rule-tests ];
          causes.host-busy = {
            metrics = [
              "pg_connector_github_consumer_oldest_unacked_age_seconds"
              "pg_repo_runner_tips_last_run_timestamp_seconds"
            ];
            clause = "unless on() (max_over_time(example_host_busy[10m]) > 0)";
          };
          counterReplacements.pg_router_requirement_blocked_total = "pg_router_requirement_blocked_seconds_total";
        };
      }
    ];
    systems = [ system ];
  };
  newPackageConfig = pkgs.writeText "alert-host-sleep-new-package.json" (
    builtins.toJSON (mkHostSleepConfig {
      repo = "new-package-fixture";
      ruleRoots = [ ./fixtures/pkgs ];
    })
  );
  twoPaths = evalWith [
    self.darwinModules.alert-contract-options
    { config.phillipgreenii.observability.alertRunbookDirs.good = ./good/rules/prom/runbooks; }
    { config.phillipgreenii.observability.alertRunbookDirs.good = ./good/rules/loki; }
  ];
  twoPathsFails =
    !(builtins.tryEval (
      builtins.deepSeq twoPaths.config.phillipgreenii.observability.alertRunbookDirs true
    )).success;
in
(lib.genAttrs (map (id: "alert-contract-negative-${id}") ids) (
  n: perId (lib.removePrefix "alert-contract-negative-" n)
))
// {
  alert-contract-negative-log-rules = runNegative {
    name = "log-rules";
    patterns = [ "log-rules-*" ];
    runner = ''alert-contract-check log-rules "$d/rules.yaml" "$d/fixtures" 2>&1 >/dev/null'';
  };
  # Every gated good rule, with its gate removed, fails H3-NO-GATE (one line per uid).
  # A rendered rule set whose option-driven threshold differs from the baseline fails C7: the checks
  # really run over the rendered file (renderedRuleSets), not over a pinned literal.
  alert-contract-negative-rendered-threshold =
    let
      dir = pkgs.runCommand "alert-rules-neg-rendered" { } ''
        mkdir -p $out
        sed 's/avg(node_load15) > 4/avg(node_load15) > 5/' ${./good/rules/prom/rules.yaml} > $out/rules.yaml
        cp -r ${./good/rules/prom/tests} $out/tests
      '';
      # Only the fixture's baseline app, so the check sees the fixture alone.
      baselineDir = pkgs.runCommand "alert-contract-neg-rendered-baseline" { } ''
        mkdir -p $out
        cp -r ${../../alerting/grafana-baseline/good} $out/good
      '';
      config = pkgs.writeText "alert-contract-neg-rendered.json" (
        builtins.toJSON {
          prometheusRuleFiles = [ "${dir}/rules.yaml" ];
          runbookDirs.good = ./good/rules/prom/runbooks;
          portRecord = ./good/alerting/port-record.json;
          inherit baselineDir;
        }
      );
    in
    pkgs.runCommand "alert-contract-negative-rendered-threshold" { nativeBuildInputs = [ tool ]; } ''
      set +e
      err=$(alert-contract-check c7 --config ${config} 2>&1 >/dev/null)
      rc=$?
      set -e
      [ "$rc" -eq 1 ] && printf '%s\n' "$err" | grep -q '^C7-' || {
        echo "want exit 1 and a C7- line, got exit $rc:" >&2
        printf '%s\n' "$err" >&2
        exit 1
      }
      touch $out
    '';
  # C8 runs its promtool test files on a bounded pool: every test file of the rule file is still run
  # (one failure line per failing file, none lost) and a progress line is printed per finished file.
  alert-contract-c8-promtool-parallel =
    pkgs.runCommand "alert-contract-c8-promtool-parallel"
      {
        nativeBuildInputs = [
          tool
          pkgs.prometheus.cli
        ];
      }
      ''
        d=${negDir}/c8-promtool-many
        set +e
        stdout=$(alert-contract-check c8 --config "$d/config.json" --root "$d" 2>"$TMPDIR/err")
        rc=$?
        set -e
        [ "$rc" -eq 1 ] || { echo "want exit 1, got $rc" >&2; exit 1; }
        [ "$(grep -c '^C8-PROMTOOL ' "$TMPDIR/err")" -eq 3 ] || {
          echo "want one C8-PROMTOOL line per test file (3):" >&2
          cat "$TMPDIR/err" >&2
          exit 1
        }
        for n in 1 2 3; do
          printf '%s\n' "$stdout" | grep -q "promtool .* $n/3 done" || { echo "no progress line $n/3:" >&2; printf '%s\n' "$stdout" >&2; exit 1; }
        done
        touch $out
      '';
  alert-contract-negative-h3-ungated =
    pkgs.runCommand "alert-contract-negative-h3-ungated" { nativeBuildInputs = [ tool ]; }
      ''
        d=${negDir}/h3-ungated
        set +e
        err=$(alert-contract-check h3 --config "$d/config.json" --root "$d" 2>&1 >/dev/null)
        set -e
        for uid in ${lib.concatStringsSep " " ungatedUids}; do
          printf '%s\n' "$err" | grep -q "^H3-NO-GATE $uid:" || {
            echo "no H3-NO-GATE line for $uid:" >&2
            printf '%s\n' "$err" >&2
            exit 1
          }
        done
        touch $out
      '';
  # The good host-sleep fixture: one rule per accepted gate form passes H1-H8 (Grafana and native
  # readers), promtool accepts every expression (C1) and runs its sleep cases, the `--suggest` output matches
  # the committed golden file and writes nothing, and the parser case table holds.
  alert-contract-good-sleep =
    pkgs.runCommand "alert-contract-good-sleep"
      {
        nativeBuildInputs = [
          tool
          pkgs.prometheus.cli
        ];
      }
      ''
        cd ${./good-sleep}
        for id in h1 h2 h3 h4 h5 h6 h7 h8 sleep; do
          alert-contract-check $id --config config-grafana.json --root .
          alert-contract-check $id --config config-prom.json --root .
        done
        alert-contract-check c1 --config config-prom.json --root .
        alert-contract-check promql-cases cases.json
        promtool test rules rule-tests/sleep.test.yaml
        # --suggest prints the shape-inferred class per uid, exits 0 and writes nothing.
        cp -r ${./good-sleep} $TMPDIR/suggest && chmod -R u+w $TMPDIR/suggest
        (cd $TMPDIR/suggest && find . | sort | xargs ls -ld > ../before.txt)
        (cd $TMPDIR/suggest && alert-contract-check --suggest --config config-grafana.json --root . > ../suggest.out)
        (cd $TMPDIR/suggest && find . | sort | xargs ls -ld > ../after.txt)
        cmp $TMPDIR/before.txt $TMPDIR/after.txt || { echo "--suggest wrote files" >&2; exit 1; }
        diff -u suggest.golden $TMPDIR/suggest.out || { echo "--suggest output differs from suggest.golden" >&2; exit 1; }
        # A PromQL syntax error in a checked expression is a usage error: exit 2.
        set +e
        alert-contract-check h3 --config syntax-error/config.json --root syntax-error 2>/dev/null
        rc=$?
        set -e
        [ "$rc" -eq 2 ] || { echo "syntax error: want exit 2, got $rc" >&2; exit 1; }
        touch $out
      '';
  # A ported rule may add a sleep gate (an extra up{job="prometheus"} series in its twin cases, at a finer
  # interval) or, for a persistent rule, a keep_firing_for bridge of 15m or more: C7 still passes.
  alert-contract-good-c7-sleep =
    pkgs.runCommand "alert-contract-good-c7-sleep"
      {
        nativeBuildInputs = [
          tool
          pkgs.prometheus.cli
        ];
      }
      ''
        cd ${./good-c7-sleep}
        for id in c7 c8 h3 h6 h8; do
          alert-contract-check $id --config config.json --root .
        done
        touch $out
      '';
  # A gated absence rule passes C8 with the three no-data cases: no data quiet, awake with its metric
  # absent fires, both present quiet. Each case removed fails with its own finding (negative/c8-gated-*).
  alert-contract-good-c8-gated-absence =
    pkgs.runCommand "alert-contract-good-c8-gated-absence"
      {
        nativeBuildInputs = [
          tool
          pkgs.prometheus.cli
        ];
      }
      ''
        cd ${./good-c8-gated}
        alert-contract-check c8 --config config.json --root .
        touch $out
      '';
  # A gated absence rule whose absence form carries an H3 self-liveness waiver is judged as an ungated
  # absence rule: the waived arm fires on empty input, so C8 needs that case, not the three gated cases.
  alert-contract-good-c8-waived-absence =
    pkgs.runCommand "alert-contract-good-c8-waived-absence"
      {
        nativeBuildInputs = [
          tool
          pkgs.prometheus.cli
        ];
      }
      ''
        cd ${./good-c8-waived}
        alert-contract-check c8 --config config.json --root .
        touch $out
      '';
  # A port record that lists only a template entry covers every baseline uid the template's fixture
  # rule files produce: C7 passes with no string entries.
  alert-contract-good-c7-template =
    pkgs.runCommand "alert-contract-good-c7-template" { nativeBuildInputs = [ tool ]; }
      ''
        cd ${./good-c7-template}
        alert-contract-check c7 --config config.json --root .
        touch $out
      '';
  # The module hands a consumer the check attribute, and the check builds over the good fixture.
  alert-host-sleep-module =
    assert hostSleepConsumer.checks.${system} ? alert-host-sleep;
    pkgs.runCommand "alert-host-sleep-module" { } ''
      # ${hostSleepConsumer.checks.${system}.alert-host-sleep}
      touch $out
    '';
  # ruleRoots finds a rule file of a new package with no config change: its ungated stamp-age rule
  # fails H3-NO-GATE (and the delete file beside it raises no error).
  alert-host-sleep-new-package =
    pkgs.runCommand "alert-host-sleep-new-package" { nativeBuildInputs = [ tool ]; }
      ''
        set +e
        err=$(alert-contract-check sleep --config ${newPackageConfig} 2>&1 >/dev/null)
        rc=$?
        set -e
        [ "$rc" -eq 1 ] || { echo "want exit 1, got $rc:" >&2; printf '%s\n' "$err" >&2; exit 1; }
        printf '%s\n' "$err" | grep -q "^H3-NO-GATE new-package-stamp-stale:" || {
          echo "no H3-NO-GATE line:" >&2
          printf '%s\n' "$err" >&2
          exit 1
        }
        touch $out
      '';
  # The harness's own mutant self-test (every shape, each with a mutant).
  alert-contract-log-rules-self-test =
    pkgs.runCommand "alert-contract-log-rules-self-test" { nativeBuildInputs = [ tool ]; }
      ''
        alert-contract-check log-rules --self-test
        touch $out
      '';
  alert-host-sleep-doc-codes = pkgs.runCommand "alert-host-sleep-doc-codes" { } ''
    export TOOL_SRC=${toolSrc} PAGE=${hostSleepPage}
    bash ${pkgs.writeText "doc-codes.sh" docCodesScript}
    touch $out
  '';
  # Negative control: a copy of the page with one code removed must fail the doc-codes logic.
  alert-host-sleep-doc-codes-negative = pkgs.runCommand "alert-host-sleep-doc-codes-negative" { } ''
    export TOOL_SRC=${toolSrc}
    export PAGE=$TMPDIR/page.md
    sed 's/H6-NO-BRIDGE//g' ${hostSleepPage} > "$PAGE"
    if cmp -s ${hostSleepPage} "$PAGE"; then echo "mutation did not change the page" >&2; exit 1; fi
    if bash ${pkgs.writeText "doc-codes.sh" docCodesScript} 2> err; then
      echo "doc-codes accepted a page missing H6-NO-BRIDGE" >&2; exit 1
    fi
    grep -q 'H6-NO-BRIDGE is missing' err || { cat err >&2; exit 1; }
    touch $out
  '';
  alert-contract-stubs-eval =
    assert stubsEval.config.phillipgreenii.observability.runbookBaseUrl == "http://runbooks.example";
    assert builtins.length stubsEval.config.phillipgreenii.observability.alertRuleFiles == 1;
    assert stubsEval.config.phillipgreenii.observability.enable;
    assert stubsEval.config.phillipgreenii.observability.dashboardProviders ? x;
    assert twoPathsFails;
    pkgs.runCommand "alert-contract-stubs-eval" { } "touch $out";
}
