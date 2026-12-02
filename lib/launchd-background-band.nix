# Shared launchd Background-band rule (nix-personal ADR 0063, amending ADR 0049).
#
# A launchd job that serves (another process waits on it for an answer) MUST NOT
# run at ProcessType = "Background" unless the operator decision is recorded in
# its `decision` field. Every Background job declares whether it serves, with a
# reason. Consumers pass rendered-job rows to `problems`; each returned string is
# one violation.
#
# Usage: launchdBackgroundBand { inherit lib; } -> { bandType; problems; ruleIds; }
{ lib }:
let
  inherit (lib) types;

  suffix = "(nix-personal ADR 0063)";

  bandType = types.nullOr (
    types.submodule {
      options = {
        serves = lib.mkOption {
          type = types.bool;
          description = "Whether another process waits on this job for an answer.";
        };
        reason = lib.mkOption {
          type = types.strMatching ".*[^[:space:]].*";
          description = "Why the job does or does not serve.";
        };
        decision = lib.mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = ''
            CR-2-form reference to the operator decision (a ruling: who, date, quoted
            words; or an open question: "open question (YYYY-MM-DD): ..."). Never a
            bead id.
          '';
        };
      };
    }
  );

  ruleIds = [
    "LB1"
    "LB2"
    "LB3"
    "LB4"
  ];

  # One row { name; label; optionPath; processType; band; signals; } -> [ message ].
  rowProblems =
    row:
    let
      isBackground = row.processType == "Background";
      hasBand = row.band != null;
      hasSignals = row.signals != [ ];
      msg =
        rule: text: "${row.optionPath}: job ${row.name} (label ${row.label}) ${rule}: ${text} ${suffix}";
    in
    if !isBackground then
      lib.optional hasBand (
        msg "LB4" "backgroundBand set on a job that is not Background; remove the stale annotation together with the flip"
      )
    else if !hasBand then
      [ (msg "LB1" "declare backgroundBand.{serves,reason}") ]
    else if !row.band.serves && hasSignals then
      [ (msg "LB3" "declares serves = false but ${lib.concatStringsSep "; " row.signals}") ]
    else if (row.band.serves || hasSignals) && row.band.decision == null then
      [
        (msg "LB2" "serving job in Background; set Standard (push heavy work to taskpolicy -b children) or record the operator decision in band.decision")
      ]
    else
      [ ];

  problems = { jobs }: lib.concatMap rowProblems jobs;
in
{
  inherit bandType problems ruleIds;
}
