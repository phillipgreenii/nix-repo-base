# Leaf option lists for the legacy-path aliases of the tool modules that moved
# from `phillipgreenii.<tool>` to `phillipgreenii.programs.<tool>` (home scope)
# or `phillipgreenii.system.programs.<tool>` (system scope). Pure data, read by
# lib/legacy-alias.nix and by tests/legacy-option-aliases.nix (the drift test
# compares each list against the options its module declares).
#
# Each entry is one tool's list of leaf option paths, relative to the tool's
# option root. The list is static because `imports` cannot depend on options.
# Removed options are listed too, so a user of the old path gets the removal
# message at the new path instead of "option does not exist".
{
  gogate = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
    ];
  };
  pg-tempo-search = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
    ];
  };
  pjira = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
    ];
  };
  pg-hooks = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [ "fixPackage" ]
      [ "landEvalPackage" ]
    ];
  };
  pg-go-mutate = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [ "gomuPackage" ]
    ];
  };
  pg-go-mutate-tui = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [ "settings" ]
    ];
  };
  pg-test-runner = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [ "config" ]
    ];
  };
  pg-nix-shim = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [ "extraVerbs" ]
    ];
  };
  pn = {
    scope = "home";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [
        "store"
        "searchDirs"
      ]
      [
        "store"
        "devbox"
      ]
      [
        "store"
        "flox"
      ]
      [
        "store"
        "keepDays"
      ]
      [
        "store"
        "keepCount"
      ]
      [
        "store"
        "postGcClearDirs"
      ]
      [
        "store"
        "postGcCommands"
      ]
      [
        "rebuild"
        "diskGuard"
        "mode"
      ]
      [
        "rebuild"
        "diskGuard"
        "floorGb"
      ]
      [
        "rebuild"
        "diskGuard"
        "growthAllowanceGb"
      ]
      [
        "rebuild"
        "diskGuard"
        "maxGrowthAllowanceGb"
      ]
      [
        "rebuild"
        "diskGuard"
        "remedy"
      ]
      [
        "telemetry"
        "enable"
      ]
      [
        "telemetry"
        "spool_dir"
      ]
      [
        "telemetry"
        "wrapperPath"
      ]
      # Removed option: still listed so the old path reaches the removal message.
      [
        "telemetry"
        "endpoint"
      ]
    ];
  };
  # The nix-darwin module of the same tool, under the system scope.
  pg-nix-shim-darwin = {
    scope = "system";
    tool = "pg-nix-shim";
    leaves = [
      [ "enable" ]
      [ "package" ]
      [ "rootSpool" ]
      [ "extraVerbs" ]
      # Removed option: see the pn entry.
      [ "rootEndpoint" ]
    ];
  };
}
