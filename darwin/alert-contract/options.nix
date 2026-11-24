# Shared alert-contract options (docs/alert-runbooks.md, "Rule contract"). Declares the NEW options
# only; the existing alertRuleFiles, logSources and metricsTargets stay with the observability
# stack (see stubs.nix for standalone evaluation). Exported as darwinModules.alert-contract-options
# as a PATH so the module system dedupes it when several repos import it.
{ lib, ... }:
{
  options.phillipgreenii.observability = {
    prometheusRuleFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Prometheus rule files (rule contract R1 to R7).";
    };
    lokiRuleFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Loki ruler rule files (same shape as Prometheus rule files).";
    };
    alertRunbookDirs = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      description = "Runbook directories by app key; the key supplies the app half of runbook_id.";
    };
    alertmanager.inhibitionSources = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "^[a-z0-9-]{1,40}$");
      default = [ ];
      description = "rule_uids that may inhibit other alerts.";
    };
    runbookBaseUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Base URL of the runbook site; set by the deployment repo.";
    };
  };
}
