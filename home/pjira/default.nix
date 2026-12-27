# pjira home-manager module — installs the generic Jira CLI (Go).
# The package is sourced from pkgs.pjira via this flake's overlays.default.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkEnableOption mkPackageOption mkIf;
  cfg = config.phillipgreenii.programs.pjira;
in
{
  imports = (import ../../lib/legacy-alias.nix { inherit lib; }).modulesFor "pjira";

  options.phillipgreenii.programs.pjira = {
    enable = mkEnableOption "generic pjira access CLI";
    package = mkPackageOption pkgs "pjira" { };
  };

  config = mkIf cfg.enable {
    home.packages = [ cfg.package ];
  };
}
