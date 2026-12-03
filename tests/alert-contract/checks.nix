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
        logSources.x = { };
        metricsTargets.x.port = 1;
        prometheusRuleFiles = [ ./good/rules/prom/rules.yaml ];
        alertRunbookDirs.good = ./good/rules/prom/runbooks;
        alertmanager.inhibitionSources = [ "good-cpu-high" ];
        runbookBaseUrl = "http://runbooks.example";
      };
    }
  ];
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
  # The good host-sleep fixture: one rule per accepted gate form passes H1-H5 (Grafana and native
  # readers), promtool accepts every expression (C1), and the parser case table holds.
  alert-contract-good-sleep =
    pkgs.runCommand "alert-contract-good-sleep" { nativeBuildInputs = [ tool ]; }
      ''
        cd ${./good-sleep}
        for id in h1 h2 h3 h4 h5; do
          alert-contract-check $id --config config-grafana.json --root .
          alert-contract-check $id --config config-prom.json --root .
        done
        alert-contract-check c1 --config config-prom.json --root .
        alert-contract-check promql-cases cases.json
        # A PromQL syntax error in a checked expression is a usage error: exit 2.
        set +e
        alert-contract-check h3 --config syntax-error/config.json --root syntax-error 2>/dev/null
        rc=$?
        set -e
        [ "$rc" -eq 2 ] || { echo "syntax error: want exit 2, got $rc" >&2; exit 1; }
        touch $out
      '';
  # The harness's own mutant self-test (every shape, each with a mutant).
  alert-contract-log-rules-self-test =
    pkgs.runCommand "alert-contract-log-rules-self-test" { nativeBuildInputs = [ tool ]; }
      ''
        alert-contract-check log-rules --self-test
        touch $out
      '';
  alert-contract-stubs-eval =
    assert stubsEval.config.phillipgreenii.observability.runbookBaseUrl == "http://runbooks.example";
    assert builtins.length stubsEval.config.phillipgreenii.observability.alertRuleFiles == 1;
    assert twoPathsFails;
    pkgs.runCommand "alert-contract-stubs-eval" { } "touch $out";
}
