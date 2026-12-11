# The alert contract over this repo's own rules (the pg-go-mutate-tui rule file) and over the
# contract's own positive fixture (tests/alert-contract/good): alert-contract-c1 .. c8 run the real
# checks over both; negative fixtures sit beside it.
let
  # The threshold an option would carry on a machine; the rule file is rendered from it.
  cpuThreshold = 4;
  # portRecord is one file, so the repo's record (alerting/port-record.json) and the fixture's are
  # read together: the lists concatenate and the undocumented ceilings add.
  repoRecord = builtins.fromJSON (builtins.readFile ../../alerting/port-record.json);
  fixtureRecord = builtins.fromJSON (builtins.readFile ./good/alerting/port-record.json);
  mergedRecord = {
    ported = repoRecord.ported ++ fixtureRecord.ported;
    new-rules = repoRecord.new-rules ++ fixtureRecord.new-rules;
    retired = repoRecord.retired ++ fixtureRecord.retired;
    undocumented = {
      ceiling = repoRecord.undocumented.ceiling + fixtureRecord.undocumented.ceiling;
      entries = repoRecord.undocumented.entries ++ fixtureRecord.undocumented.entries;
    };
  };
in
{
  phillipgreenii.alertContract = {
    repo = "nix-repo-base";
    prometheusRuleFiles = [ ../../modules/pg-go-mutate/pg-go-mutate-tui/alerting/rules.yaml ];
    # The good Prometheus rules are rendered from an option value (not a registered source file),
    # so the same checks run over a rule file whose threshold is configurable per machine.
    renderedRuleSets.good-prom = {
      text =
        _pkgs:
        builtins.replaceStrings [ "avg(node_load15) > 4" ] [ "avg(node_load15) > ${toString cpuThreshold}" ]
          (builtins.readFile ./good/rules/prom/rules.yaml);
      tests = ./good/rules/prom/tests;
    };
    lokiRuleFiles = [ ./good/rules/loki/rules.yaml ];
    grafanaRuleFiles = [ ./good/alerting/legacy.yaml ];
    grafanaDeleteFiles = [
      ../../modules/pg-go-mutate/pg-go-mutate-tui/alerting-delete.yaml
      ./good/alerting/good-delete.yaml
    ];
    runbookDirs.good = ./good/rules/prom/runbooks;
    runbookDirs.pg-go-mutate-tui = ../../modules/pg-go-mutate/pg-go-mutate-tui/alerting/runbooks;
    portRecord = builtins.toFile "alert-contract-port-record.json" (builtins.toJSON mergedRecord);
    # The repo's baseline directory holds one directory per app: the ported app and the fixture's `good`.
    baselineDir = ../../alerting/grafana-baseline;
    logSourceNames = [ "good-svc" ];
    templates.good-tpl = {
      ruleFiles = [
        ./good/tpl/a/rules.yaml
        ./good/tpl/b/rules.yaml
      ];
      deleteFiles = [
        ./good/tpl/delete-a.yaml
        ./good/tpl/delete-b.yaml
      ];
    };
  };
}
