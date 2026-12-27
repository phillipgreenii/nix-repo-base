# Eval-level test for the pn rebuild.toml disk-guard rendering. Evaluates
# home/pn/default.nix with a stubbed home-manager option surface and returns the
# generated file source for the defaults (mode = "warn") and for mode = "off" (a non-default value), plus whether an
# invalid mode fails evaluation. Consumed by the pn-rebuild-toml flake check,
# which reads the sources inside a runCommand (no import from derivation).
{ pkgs }:
let
  inherit (pkgs) lib;
  mk =
    diskGuard:
    (lib.evalModules {
      modules = [
        ../home/pn/default.nix
        (
          { lib, ... }:
          {
            # mkRemovedOptionModule reports through assertions.
            options.assertions = lib.mkOption {
              type = lib.types.listOf lib.types.unspecified;
              default = [ ];
            };
          }
        )
        (
          { lib, ... }:
          {
            options.home = {
              packages = lib.mkOption {
                type = lib.types.listOf lib.types.anything;
                default = [ ];
              };
              file = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              activation = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
            };
            options.warnings = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
            };
            config = {
              _module.args.pkgs = pkgs // {
                pg-nix-log-wrapped = pkgs.hello;
                pn = pkgs.hello;
              };
              phillipgreenii.programs.pn = {
                enable = true;
                rebuild.diskGuard = diskGuard;
              };
            };
          }
        )
      ];
    }).config;
  key = ".config/pn/rebuild.toml";
in
{
  defaultSource = (mk { }).home.file.${key}.source;
  offSource = (mk { mode = "off"; }).home.file.${key}.source;
  bogusFails =
    !(builtins.tryEval (mk { mode = "bogus"; }).phillipgreenii.programs.pn.rebuild.diskGuard.mode)
    .success;
}
