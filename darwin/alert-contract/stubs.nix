# Option stubs for sibling repos' standalone evaluation tests: the shared alert-contract options
# plus stubs of the three existing observability options (real ones live in the observability
# stack). Exported as darwinModules.alert-contract-option-stubs.
{ lib, ... }:
{
  imports = [ ./options.nix ];
  options.phillipgreenii.observability = {
    alertRuleFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
    };
    logSources = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
    metricsTargets = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
  };
}
