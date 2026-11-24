# The alert contract over the contract's own positive fixture (tests/alert-contract/good):
# alert-contract-c1 .. c8 run the real checks here; negative fixtures sit beside it.
{
  phillipgreenii.alertContract = {
    repo = "base-fixture";
    prometheusRuleFiles = [ ./good/rules/prom/rules.yaml ];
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
