# Unit tests for lib/launchd-background-band.nix (nix-personal ADR 0063).
# Returns a list of failure strings (empty on success); wired into the flake
# check `launchd-background-band-tests`.
{ lib }:
let
  band = import ./launchd-background-band.nix { inherit lib; };

  row =
    {
      processType ? null,
      band ? null,
      signals ? [ ],
    }:
    {
      name = "job";
      label = "org.example.job";
      optionPath = "services.example.jobs.job";
      inherit processType band signals;
    };

  decisionText = "Phillip, 2026-12-02: \"keep this job in Background\"";
  sockets = [ "launchd Sockets" ];

  none = {
    serves = false;
    reason = "batch job nobody waits on";
    decision = null;
  };
  servesNoDecision = {
    serves = true;
    reason = "answers scrapes";
    decision = null;
  };
  servesDecided = {
    serves = true;
    reason = "answers scrapes";
    decision = decisionText;
  };

  run = r: band.problems { jobs = [ r ]; };

  passCases = {
    standardNoBand = row { processType = "Standard"; };
    nullNoBand = row { };
    backgroundNotServing = row {
      processType = "Background";
      band = none;
    };
    backgroundServingDecided = row {
      processType = "Background";
      band = servesDecided;
    };
  };

  # LB4 control has empty signals so it matches LB4 alone.
  negativeCases = {
    LB1 = row { processType = "Background"; };
    LB2 = row {
      processType = "Background";
      band = servesNoDecision;
    };
    LB3 = row {
      processType = "Background";
      band = none;
      signals = sockets;
    };
    LB4 = row {
      processType = "Standard";
      band = none;
    };
  };

  passFailures = lib.concatLists (
    lib.mapAttrsToList (
      n: r: lib.optional (run r != [ ]) "pass case ${n} returned ${builtins.toJSON (run r)}"
    ) passCases
  );

  negFailures = lib.concatLists (
    lib.mapAttrsToList (
      id: r:
      let
        out = run r;
      in
      lib.optional (
        builtins.length out != 1 || !(lib.hasInfix " ${id}: " (builtins.head out))
      ) "negative case ${id} expected exactly one ${id} problem, got ${builtins.toJSON out}"
    ) negativeCases
  );

  # Every message names option path, name, label, and ends with the ADR reference.
  shapeFailures = lib.concatLists (
    lib.mapAttrsToList (
      id: r:
      lib.concatMap (
        m:
        lib.optional (
          !(
            lib.hasInfix "services.example.jobs.job" m
            && lib.hasInfix "job job " m
            && lib.hasInfix "org.example.job" m
            && lib.hasInfix "nix-personal ADR 0063" m
            && lib.hasSuffix "(nix-personal ADR 0063)" m
          )
        ) "case ${id} message malformed: ${m}"
      ) (run r)
    ) negativeCases
  );

  # Mutant control: every rule id is produced by some negative case.
  coveredIds = lib.concatMap (r: map (m: lib.head (builtins.match ".* (LB[0-9]+): .*" m)) (run r)) (
    lib.attrValues negativeCases
  );
  mutantFailures = map (id: "rule ${id} has no negative case") (
    lib.filter (id: !(lib.elem id coveredIds)) band.ruleIds
  );

  # Several rows: one message per violating row only.
  multiFailures =
    let
      out = band.problems {
        jobs = lib.attrValues passCases ++ lib.attrValues negativeCases;
      };
    in
    lib.optional (
      builtins.length out != 4
    ) "mixed rows expected 4 problems, got ${builtins.toJSON out}";

  # bandType: blank decision rejected; valid ones accepted; serves/reason required.
  evalBand =
    value:
    (lib.evalModules {
      modules = [
        {
          options.b = lib.mkOption { type = band.bandType; };
          config.b = value;
        }
      ];
    }).config.b;
  accepts = value: (builtins.tryEval (builtins.deepSeq (evalBand value) true)).success;
  typeFailures =
    lib.optional (!accepts null) "null band must be accepted"
    ++ lib.optional (
      !accepts {
        serves = true;
        reason = "r";
        decision = decisionText;
      }
    ) "valid band rejected"
    ++ lib.optional (
      !accepts {
        serves = false;
        reason = "r";
      }
    ) "band without decision rejected"
    ++
      lib.concatMap
        (
          d:
          lib.optional (accepts {
            serves = true;
            reason = "r";
            decision = d;
          }) "blank decision ${builtins.toJSON d} accepted"
        )
        [
          ""
          "   "
          "  \n\t"
        ]
    ++ lib.optional (accepts {
      serves = true;
      reason = "  ";
    }) "blank reason accepted"
    ++ lib.optional (accepts { serves = true; }) "missing reason accepted";
in
passFailures ++ negFailures ++ shapeFailures ++ mutantFailures ++ multiFailures ++ typeFailures
