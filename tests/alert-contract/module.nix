# The alert contract over the contract's own positive fixture (tests/alert-contract/good):
# alert-contract-c1 .. c8 run the real checks here; negative fixtures sit beside it.
let
  # The threshold an option would carry on a machine; the rule file is rendered from it.
  cpuThreshold = 4;
in
{
  phillipgreenii.alertContract = {
    repo = "base-fixture";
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
    grafanaDeleteFiles = [ ./good/alerting/good-delete.yaml ];
    runbookDirs.good = ./good/rules/prom/runbooks;
    portRecord = ./good/alerting/port-record.json;
    baselineDir = ./good/alerting/grafana-baseline;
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
