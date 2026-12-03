# The JSON config of `alert-contract-check sleep` (docs/alert-host-sleep.md), built from the options of
# flakeModules.alert-host-sleep. Exported as `lib.mkAlertHostSleepConfig` and used by the module and by its
# tests, so a test exercises the same rule-file selection a consumer gets.
#
#   mkAlertHostSleepConfig { inherit lib; } { repo = "..."; ruleRoots = [ ./packages ]; ... }
#
# ruleRoots are resolved here, at eval time, with lib.fileset and the selector of the
# check-grafana-alert-uids hook (`(^|/)grafana/alerting/.*\.ya?ml$` minus `(^|/)rule-tests[^/]*/` and
# `\.test\.ya?ml$`): a new package directory is checked with no config change, and only the selected YAML
# files are copied into the store. A selected file with no rule groups (a `*-delete.yaml` holding only a
# `deleteRules:` block) contributes no rules.
{ lib }:
cfg:
let
  c = {
    repo = "repo";
    ruleRoots = [ ];
    grafanaRuleFiles = [ ];
    prometheusRuleFiles = [ ];
    lokiRuleFiles = [ ];
    testRoots = [ ];
    monotonicAges = [ ];
    causes = { };
    counterReplacements = { };
    waiverCeiling = 0;
  }
  // cfg;
  isYaml = f: f.hasExt "yaml" || f.hasExt "yml";
  # The check-grafana-alert-uids selector, on the path relative to its root.
  selected =
    rel:
    builtins.match "(.*/)?grafana/alerting/.*\\.ya?ml" rel != null
    && builtins.match "(.*/)?rule-tests[^/]*/.*" rel == null
    && builtins.match ".*\\.test\\.ya?ml" rel == null;
  rulesUnder =
    root:
    builtins.filter (f: selected (lib.removePrefix "${toString root}/" (toString f))) (
      lib.fileset.toList (lib.fileset.fileFilter isYaml root)
    );
  # Only the YAML files of a test root are copied (the promtool cases of H8).
  yamlOnly =
    root:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.fileFilter isYaml root;
    };
in
{
  inherit (c)
    repo
    prometheusRuleFiles
    lokiRuleFiles
    monotonicAges
    causes
    counterReplacements
    waiverCeiling
    ;
  grafanaRuleFiles = lib.concatMap rulesUnder c.ruleRoots ++ c.grafanaRuleFiles;
  testRoots = map yamlOnly c.testRoots;
}
