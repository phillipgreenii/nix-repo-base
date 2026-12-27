# Evaluates every tool module that moved to phillipgreenii.programs.<tool>
# (home scope) or phillipgreenii.system.programs.<tool> (system scope) ALONE,
# with a narrow option-surface stub, and checks its legacy-path aliases
# (lib/legacy-alias.nix). Returns { failures = [ "<description>" ... ]; }; the
# flake check fails when the list is not empty.
#
# Covered, for every tool module in the table below:
#   (a) the new path alone works and raises no warning;
#   (b) the old path alone has the same effect and raises exactly ONE warning
#       naming the old path, the new path and the removal date;
#   (c) an old-path mkDefault loses to a new-path plain value, and an old-path
#       plain value beats a new-path mkDefault;
#   (d) differing scalar values at both paths fail evaluation, list values merge;
#   (e) pn's nested subtrees go through the aliases leaf by leaf;
#   (f) each module is evaluated alone (the table is one evalModules per tool);
#   (g) drift: the leaf list equals the options the module declares;
#   (h) the removed options give their removal message on both paths.
{ lib, pkgs }:
let
  legacy = import ../lib/legacy-alias.nix { inherit lib; };

  # Option surface the home modules write to. Declared as loose types: the real
  # home-manager options are not available in this repo.
  homeStub = {
    options = {
      home = {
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
      xdg.configFile = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
      };
      programs.tldr = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
        customPages = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
      };
      warnings = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
      };
      assertions = lib.mkOption {
        type = lib.types.listOf lib.types.anything;
        default = [ ];
      };
    };
  };
  darwinStub = import ./pg-nix-shim-darwin-stubs.nix { inherit lib pkgs; };

  modulePath = {
    gogate = ../home/gogate/default.nix;
    pg-tempo-search = ../home/pg-tempo-search/default.nix;
    pjira = ../home/pjira/default.nix;
    pg-hooks = ../home/pg-hooks/default.nix;
    pg-go-mutate = ../home/pg-go-mutate/default.nix;
    pg-go-mutate-tui = ../home/pg-go-mutate-tui/default.nix;
    pg-test-runner = ../home/pg-test-runner/default.nix;
    pg-nix-shim = ../home/pg-nix-shim/default.nix;
    pn = ../home/pn/default.nix;
    pg-nix-shim-darwin = ../darwin/modules/pg-nix-shim/default.nix;
  };
  keys = builtins.attrNames modulePath;

  evalFor =
    key: extra:
    lib.evalModules {
      specialArgs = { inherit pkgs; };
      modules = [
        (if key == "pg-nix-shim-darwin" then darwinStub else homeStub)
        modulePath.${key}
      ]
      ++ extra;
    };

  at = path: value: lib.setAttrByPath path value;
  oldOf = legacy.fromOf;
  newOf = legacy.toOf;
  dotted = lib.concatStringsSep ".";

  ok = e: (builtins.tryEval (builtins.deepSeq e true)).success;
  warningsOf = e: e.config.warnings;
  pkgA = pkgs.hello;
  pkgB = pkgs.cowsay;
  # The probe leaf every tool has: `package` (a derivation, never forced unless
  # a module config reads it, and the modules stay disabled).
  probe = key: e: (lib.getAttrFromPath (newOf key ++ [ "package" ]) e.config).name;

  perKey =
    key:
    let
      old = oldOf key;
      new = newOf key;
      pkgOld = v: at (old ++ [ "package" ]) v;
      pkgNew = v: at (new ++ [ "package" ]) v;
      tag = s: "${key}: ${s}";

      newOnly = evalFor key [ (pkgNew pkgA) ];
      oldOnly = evalFor key [ (pkgOld pkgA) ];
      none = evalFor key [ ];
      oldDefault = evalFor key [
        (pkgOld (lib.mkDefault pkgA))
        (pkgNew pkgB)
      ];
      newDefault = evalFor key [
        (pkgOld pkgA)
        (pkgNew (lib.mkDefault pkgB))
      ];
      differing = evalFor key [
        (pkgOld pkgA)
        (pkgNew pkgB)
      ];
      w = warningsOf oldOnly;
    in
    lib.optional (probe key newOnly != pkgA.name) (tag "(a) new path value not effective")
    ++ lib.optional (warningsOf newOnly != [ ]) (tag "(a) new path alone must not warn")
    ++ lib.optional (warningsOf none != [ ]) (tag "(a) nothing set must not warn")
    ++ lib.optional (probe key oldOnly != pkgA.name) (tag "(b) old path value not effective")
    ++
      lib.optional
        (
          lib.length w != 1
          || !(lib.hasInfix (dotted old) (lib.head w))
          || !(lib.hasInfix (dotted new) (lib.head w))
          || !(lib.hasInfix legacy.removalDate (lib.head w))
        )
        (
          tag "(b) old path must raise exactly one warning naming old path, new path and date: ${builtins.toJSON w}"
        )
    ++ lib.optional (probe key oldDefault != pkgB.name) (
      tag "(c) old mkDefault must lose to new plain value"
    )
    ++ lib.optional (probe key newDefault != pkgA.name) (tag "(c) old plain must beat new mkDefault")
    ++ lib.optional (ok (probe key differing)) (
      tag "(d) differing values at both paths must fail evaluation"
    );

  # (g) the leaf list equals the options the module declares.
  drift =
    key:
    let
      e = evalFor key [ ];
      declared = map (d: dotted (lib.drop (lib.length (newOf key)) d.loc)) (
        lib.optionAttrSetToDocList (lib.getAttrFromPath (newOf key) e.options)
      );
      listed = map dotted (legacy.leavesOf key);
      sorted = lib.sort (a: b: a < b);
    in
    lib.optional (sorted declared != sorted listed)
      "${key}: (g) leaf list drifted from the module's options; declared=${builtins.toJSON (sorted declared)} listed=${builtins.toJSON (sorted listed)}";

  # (e) every pn leaf set through the old path reads back at the new path.
  pnValues = [
    {
      leaf = [ "enable" ];
      v = true;
    }
    {
      leaf = [
        "store"
        "searchDirs"
      ];
      v = [ "/a" ];
    }
    {
      leaf = [
        "store"
        "devbox"
      ];
      v = true;
    }
    {
      leaf = [
        "store"
        "flox"
      ];
      v = true;
    }
    {
      leaf = [
        "store"
        "keepDays"
      ];
      v = 5;
    }
    {
      leaf = [
        "store"
        "keepCount"
      ];
      v = 7;
    }
    {
      leaf = [
        "store"
        "postGcClearDirs"
      ];
      v = [ "/c" ];
    }
    {
      leaf = [
        "store"
        "postGcCommands"
      ];
      v = [
        [
          "x"
          "y"
        ]
      ];
    }
    {
      leaf = [
        "rebuild"
        "diskGuard"
        "mode"
      ];
      v = "off";
    }
    {
      leaf = [
        "rebuild"
        "diskGuard"
        "floorGb"
      ];
      v = 1;
    }
    {
      leaf = [
        "rebuild"
        "diskGuard"
        "growthAllowanceGb"
      ];
      v = 2;
    }
    {
      leaf = [
        "rebuild"
        "diskGuard"
        "maxGrowthAllowanceGb"
      ];
      v = 3;
    }
    {
      leaf = [
        "rebuild"
        "diskGuard"
        "remedy"
      ];
      v = "do it";
    }
    {
      leaf = [
        "telemetry"
        "enable"
      ];
      v = true;
    }
    {
      leaf = [
        "telemetry"
        "spool_dir"
      ];
      v = "/spool";
    }
    {
      leaf = [
        "telemetry"
        "wrapperPath"
      ];
      v = "/nix/store/x-wrapper";
    }
  ];
  pnChecks = lib.concatMap (
    { leaf, v }:
    let
      e = evalFor "pn" [ (at (oldOf "pn" ++ leaf) v) ];
      got = lib.getAttrFromPath (newOf "pn" ++ leaf) e.config;
    in
    lib.optional (
      got != v
    ) "pn: (e) ${dotted leaf} set at the old path reads back as ${builtins.toJSON got}"
  ) pnValues;
  # (e) pn's nested assignment form through the old path.
  pnNested =
    let
      e = evalFor "pn" [ { phillipgreenii.pn.telemetry.spool_dir = "/n"; } ];
    in
    lib.optional (
      e.config.phillipgreenii.programs.pn.telemetry.spool_dir != "/n"
    ) "pn: (e) nested old-path assignment not effective";

  # (d) lists merge silently, bools differ -> error, strings differ -> error.
  pnMerge =
    let
      lists = evalFor "pn" [
        { phillipgreenii.pn.store.searchDirs = [ "/a" ]; }
        { phillipgreenii.programs.pn.store.searchDirs = [ "/b" ]; }
      ];
      bools = evalFor "pn" [
        { phillipgreenii.pn.store.devbox = true; }
        { phillipgreenii.programs.pn.store.devbox = false; }
      ];
      strs = evalFor "pn" [
        { phillipgreenii.pn.telemetry.spool_dir = "/a"; }
        { phillipgreenii.programs.pn.telemetry.spool_dir = "/b"; }
      ];
      merged = lib.sort (a: b: a < b) lists.config.phillipgreenii.programs.pn.store.searchDirs;
    in
    lib.optional (
      merged != [
        "/a"
        "/b"
      ]
    ) "pn: (d) list leaves must merge across both paths"
    ++ lib.optional (ok bools.config.phillipgreenii.programs.pn.store.devbox) "pn: (d) differing bools must fail"
    ++ lib.optional (ok strs.config.phillipgreenii.programs.pn.telemetry.spool_dir) "pn: (d) differing strings must fail";

  # (c) mkDefault set the way nix-agent-support's capability sets it.
  pnDefault =
    let
      e = evalFor "pn" [
        { phillipgreenii.pn.enable = lib.mkDefault true; }
        { phillipgreenii.programs.pn.enable = false; }
      ];
    in
    lib.optional e.config.phillipgreenii.programs.pn.enable "pn: (c) old-path mkDefault enable must lose to new-path false";

  # (h) removed options.
  removedChecks =
    let
      msgs = e: map (a: a.message) (lib.filter (a: !a.assertion) e.config.assertions);
      case =
        key: leaf: word:
        let
          viaOld = evalFor key [ (at (oldOf key ++ leaf) "x") ];
          viaNew = evalFor key [ (at (newOf key ++ leaf) "x") ];
          has =
            e:
            lib.any (m: lib.hasInfix "${word} was removed" m && lib.hasInfix (dotted (newOf key)) m) (msgs e);
        in
        lib.optional (
          !has viaOld
        ) "${key}: (h) old path ${word} lacks the removal message naming the new path"
        ++ lib.optional (!has viaNew) "${key}: (h) new path ${word} lacks the removal message";
    in
    case "pn" [ "telemetry" "endpoint" ] "telemetry.endpoint"
    ++ case "pg-nix-shim-darwin" [ "rootEndpoint" ] "rootEndpoint";
in
{
  failures =
    lib.concatMap perKey keys
    ++ lib.concatMap drift keys
    ++ pnChecks
    ++ pnNested
    ++ pnMerge
    ++ pnDefault
    ++ removedChecks;
}
