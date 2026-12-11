{
  config,
  lib,
  ...
}:
let
  obs = config.phillipgreenii.observability;
in
{
  # Mirrors darwin/modules/pn/default.nix exactly: phillipgreenii.observability.*
  # is a darwin/system-scope option declared in phillipgreenii-nix-support-apps
  # and cannot be set from a home-manager module. Unlike pn, pg-go-mutate-tui
  # also runs a /metrics endpoint and contributes an alert rule file, so all
  # three registrations are needed here, not just logSources.
  config = lib.mkIf (obs.enable or false) {
    phillipgreenii.observability = {
      logSources.pg-go-mutate-tui = { };
      metricsTargets.pg-go-mutate-tui = {
        port = 9464;
        # No launchd job serves this target: pg-go-mutate-tui is an interactive
        # TUI that exposes /metrics only while it runs, so the Background-band
        # check in support-apps skips it instead of requiring servedBy.
        noLaunchdJobReason = "Phillip, 2026-12-07: \"3) a\"; the TUI serves /metrics only while it runs and has no launchd job";
      };
      # The rules are native Prometheus rules; Grafana keeps only the deleteRules file that removes the
      # rules it provisioned before the port.
      alertRuleFiles = [ ../../../modules/pg-go-mutate/pg-go-mutate-tui/alerting-delete.yaml ];
      prometheusRuleFiles = [ ../../../modules/pg-go-mutate/pg-go-mutate-tui/alerting/rules.yaml ];
      alertRunbookDirs.pg-go-mutate-tui = ../../../modules/pg-go-mutate/pg-go-mutate-tui/alerting/runbooks;
    };
  };
}
