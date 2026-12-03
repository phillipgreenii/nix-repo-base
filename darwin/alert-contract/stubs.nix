# Option stubs for sibling repos' standalone evaluation tests: the shared alert-contract options
# plus stubs of the existing observability options (real ones live in the observability
# stack). `logSources` and `metricsTargets` stay untyped (`attrsOf anything`): their typed
# submodules live in the observability stack, and a test that asserts those submodules' defaults
# declares them itself. Exported as darwinModules.alert-contract-option-stubs.
{ lib, ... }:
{
  imports = [ ./options.nix ];
  options.phillipgreenii.observability = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
    };
    dashboardProviders = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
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
