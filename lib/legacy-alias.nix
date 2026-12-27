# Per-leaf legacy option aliases for the tool modules that moved from
# `phillipgreenii.<tool>` to `phillipgreenii.programs.<tool>` (home scope) or
# `phillipgreenii.system.programs.<tool>` (system scope). See the ADR
# "Tool modules use phillipgreenii.programs.<tool>".
#
# Usage, inside a tool's OWN module (never one shared table: a rename onto an
# undeclared target fails the whole evaluation, and consumers import some tool
# modules individually):
#
#   imports = (import ../../lib/legacy-alias.nix { inherit lib; }).modulesFor "pn";
#
# `modulesFor` returns one `lib.mkAliasOptionModule` per leaf plus ONE warning
# module. Per-leaf (not whole-tree) aliasing keeps priorities working
# (`phillipgreenii.pn.enable = lib.mkDefault true` still loses to a plain
# new-path value), as well as nested assignment, mkIf/mkMerge and
# self-referencing defaults. `mkAliasOptionModule` itself never warns; the
# single warning below is the only one, and it appears only when a leaf of the
# old path is defined.
#
# The removal date is NOT self-enforcing: Nix cannot read the clock. The warning
# text and the removal work item are the only enforcement.
{ lib }:
let
  data = import ./legacy-alias-leaves.nix;
  removalDate = "2027-01-23";

  entry = key: data.${key} or (throw "legacy-alias: no leaf list for '${key}'");
  toolOf = key: (entry key).tool or key;
  fromOf = key: [
    "phillipgreenii"
    (toolOf key)
  ];
  toOf =
    key:
    if (entry key).scope == "system" then
      [
        "phillipgreenii"
        "system"
        "programs"
        (toolOf key)
      ]
    else
      [
        "phillipgreenii"
        "programs"
        (toolOf key)
      ];
  leavesOf = key: (entry key).leaves;
in
{
  inherit
    removalDate
    fromOf
    toOf
    leavesOf
    ;

  modulesFor =
    key:
    let
      from = fromOf key;
      to = toOf key;
      leaves = leavesOf key;
      fromStr = lib.concatStringsSep "." from;
      toStr = lib.concatStringsSep "." to;
    in
    map (l: lib.mkAliasOptionModule (from ++ l) (to ++ l)) leaves
    ++ [
      (
        { options, ... }:
        {
          warnings =
            lib.optional (lib.any (l: (lib.getAttrFromPath (from ++ l) options).isDefined) leaves)
              "${fromStr} is deprecated; use ${toStr}; the alias is scheduled for removal on or after ${removalDate} (the date may be postponed)";
        }
      )
    ];
}
