# Alert contract checks C1 to C8 (docs/alert-runbooks.md, "Contract checks") as a flake-parts
# module. A producing repo imports it, sets phillipgreenii.alertContract.* to what it registers,
# and gets the check attributes alert-contract-c1 .. alert-contract-c8, each running
# `alert-contract-check <id>` over that registration.
{
  lib,
  config,
  ...
}:
let
  cfg = config.phillipgreenii.alertContract;
  inherit (lib) mkOption types;
  pathList = mkOption {
    type = types.listOf types.path;
    default = [ ];
  };
  # A rule file's checks read its siblings (tests/ and tests/loki/), and builtins.toJSON copies a
  # lone path into the store without them. Interpolating the file's directory stores the whole
  # directory, so the file is referenced through it.
  withSiblings = p: "${builtins.dirOf p}/${builtins.baseNameOf p}";
  # The rule files of the rendered sets of one engine, built for `pkgs`: each set is a store
  # directory holding rules.yaml (the text its `text` function renders from the module options) and
  # a copy of its committed `tests/` directory, so every check reads it as it reads a source file.
  # The rendering runs inside a build derivation (no import from derivation).
  renderedFiles =
    pkgs: engine:
    lib.mapAttrsToList (
      name: set:
      let
        dir = pkgs.runCommand "alert-rules-${name}" { rules = set.text pkgs; } ''
          mkdir -p $out
          printf '%s\n' "$rules" > $out/rules.yaml
          cp -r ${set.tests} $out/tests
          chmod -R u+w $out
        '';
      in
      "${dir}/rules.yaml"
    ) (lib.filterAttrs (_: set: set.engine == engine) cfg.renderedRuleSets);
  configJson = pkgs: {
    prometheusRuleFiles = map withSiblings cfg.prometheusRuleFiles ++ renderedFiles pkgs "prometheus";
    lokiRuleFiles = map withSiblings cfg.lokiRuleFiles ++ renderedFiles pkgs "loki";
    inherit (cfg)
      repo
      grafanaRuleFiles
      grafanaDeleteFiles
      runbookDirs
      portRecord
      baselineDir
      logSourceNames
      ;
    templates = lib.mapAttrs (_: t: {
      inherit (t) deleteFiles engine;
      ruleFiles = map withSiblings t.ruleFiles;
    }) cfg.templates;
  };
in
{
  options.phillipgreenii.alertContract = {
    repo = mkOption {
      type = types.str;
      default = "repo";
      description = "Label of the producing repo, used in messages.";
    };
    prometheusRuleFiles = pathList;
    lokiRuleFiles = pathList;
    renderedRuleSets = mkOption {
      default = { };
      description = ''
        Rule files whose values come from module options, by set name. `text` receives `pkgs` and
        returns the rule YAML as a string, rendered from the option values (or their defaults) the
        repo's checks run over; `tests` is the committed tests directory copied beside it. The
        checks run over the rendered file exactly as over a registered source file, so C1 to C8
        apply; a machine's own option values take effect in the machine build, not here.
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            engine = mkOption {
              type = types.enum [
                "prometheus"
                "loki"
              ];
              default = "prometheus";
            };
            text = mkOption {
              type = types.functionTo types.str;
              description = "pkgs -> the rule YAML text.";
            };
            tests = mkOption {
              type = types.path;
              description = "The committed tests directory (tests/*.test.yaml, tests/loki/) of the set.";
            };
          };
        }
      );
    };
    grafanaRuleFiles = pathList;
    grafanaDeleteFiles = pathList;
    runbookDirs = mkOption {
      type = types.attrsOf types.path;
      default = { };
      description = "Runbook directory by app key (the same value as alertRunbookDirs).";
    };
    portRecord = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "alerting/port-record.json; null is allowed only when no rule files are registered.";
    };
    baselineDir = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "alerting/grafana-baseline; null skips C7.";
    };
    logSourceNames = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Names of the logSources the repo's modules register (for C5).";
    };
    templates = mkOption {
      default = { };
      description = "Generated rule sets, by template name, rendered for the template's fixture instances.";
      type = types.attrsOf (
        types.submodule {
          options = {
            ruleFiles = pathList;
            deleteFiles = pathList;
            engine = mkOption {
              type = types.enum [
                "prometheus"
                "loki"
              ];
              default = "prometheus";
            };
          };
        }
      );
    };
  };

  config.perSystem =
    { pkgs, ... }:
    let
      tool = import ../modules/alert-contract-check { inherit pkgs; };
      configFile = pkgs.writeText "alert-contract-config.json" (builtins.toJSON (configJson pkgs));
      mk =
        id:
        pkgs.runCommand "alert-contract-${id}" { nativeBuildInputs = [ tool ]; } ''
          alert-contract-check ${id} --config ${configFile}
          touch $out
        '';
    in
    {
      checks = lib.genAttrs (map (n: "alert-contract-c${toString n}") (lib.range 1 8)) (
        name: mk (lib.removePrefix "alert-contract-" name)
      );
    };
}
