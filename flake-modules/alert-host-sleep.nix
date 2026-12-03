# The host-sleep check of alert rules (docs/alert-host-sleep.md) as a flake-parts module. A repo imports it,
# sets phillipgreenii.alertHostSleep.* to where its rules and promtool cases live, and gets the check
# attribute `alert-host-sleep`, which runs `alert-contract-check sleep` (H1-H8) over them. It is separate from
# flakeModules.alert-contract: no port record, and not tied to the pilot's relock gate.
{
  lib,
  config,
  ...
}:
let
  cfg = config.phillipgreenii.alertHostSleep;
  inherit (lib) mkOption types;
  pathList =
    description:
    mkOption {
      type = types.listOf types.path;
      default = [ ];
      inherit description;
    };
  mkConfig = import ./alert-host-sleep-config.nix { inherit lib; };
in
{
  options.phillipgreenii.alertHostSleep = {
    repo = mkOption {
      type = types.str;
      default = "repo";
      description = "Label of the repo, used in messages.";
    };
    ruleRoots = pathList ''
      Directories searched at eval time for Grafana rule files: every `*.yaml` or `*.yml` under a
      `grafana/alerting/` directory, minus `rule-tests*/` directories and `*.test.yaml` files (the
      check-grafana-alert-uids selector). A new package directory is checked with no config change.
    '';
    grafanaRuleFiles = pathList "Grafana rule files outside ruleRoots, each named explicitly.";
    prometheusRuleFiles = pathList "Native Prometheus rule files.";
    lokiRuleFiles = pathList "Native Loki rule files (outside H3, H4, H6 and H8 by engine).";
    testRoots = pathList ''
      Directories holding the promtool cases H8 reads: every `*.test.yaml` or `*.test.yml` below them,
      recursively (only YAML is copied into the store). A case is matched to a rule by `alertname: <uid>`
      in its `alert_rule_test`. A gap of a series is a run of `_` or `stale` steps in its `values` (open when
      the series ends); its length is the step count times the case's `interval` (else the file's
      `evaluation_interval`, else 1m); a persistent rule needs a gap of 7m or more.
    '';
    monotonicAges = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Metric names of `*_age_seconds` ages that do not grow while the host sleeps (H2 does not read them as stamp ages).";
    };
    causes = mkOption {
      default = { };
      description = ''
        Per-repo causes for H7, by name. A non-event rule that reads a metric matching one of `metrics`
        (anchored regular expressions) must carry `clause` (for example `unless on() (<expr>)`) as a filter.
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            metrics = mkOption {
              type = types.listOf types.str;
              description = "Metric names, or anchored regular expressions, the cause covers.";
            };
            clause = mkOption {
              type = types.str;
              description = "The filter clause, as PromQL text starting with its operator, e.g. `unless on() (...)`.";
            };
          };
        }
      );
    };
    counterReplacements = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Old counter name to its replacement; H7 rejects the old counter inside increase() or rate().";
    };
    waiverCeiling = mkOption {
      type = types.ints.unsigned;
      default = 0;
      description = "The most `sleep_waive` waivers the repo may carry (H1-CEILING). Unset means none are allowed.";
    };
  };

  config.perSystem =
    { pkgs, ... }:
    let
      tool = import ../modules/alert-contract-check { inherit pkgs; };
      configFile = pkgs.writeText "alert-host-sleep-config.json" (builtins.toJSON (mkConfig cfg));
    in
    {
      checks.alert-host-sleep = pkgs.runCommand "alert-host-sleep" { nativeBuildInputs = [ tool ]; } ''
        alert-contract-check sleep --config ${configFile}
        touch $out
      '';
    };
}
