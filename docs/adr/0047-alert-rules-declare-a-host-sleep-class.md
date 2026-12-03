# ADR-0047: Alert rules declare a host-sleep class

**Date:** 2026-12-02
**Status:** Proposed
**Deciders:** Phillip Green II (approval pending; written by Claude)

## Context

On 2026-12-01 about 15 alert rules were researched and fixed one at a time for the same few
mistakes. The host sleeps (an hourly Maintenance Sleep on AC power, gaps of up to 77 minutes on
battery), Prometheus scrapes nothing while it sleeps, and Grafana replays the evaluations it missed
at their original timestamps. Wall-clock ages keep growing across a sleep, and an instant query
returns nothing after a gap of more than 5 minutes, which sends a rule to NoData.

The convention was held only by per-rule pins in per-package scripts. A new rule, or a new package,
got no protection.

## Decision

The full normative text is the convention page [docs/alert-host-sleep.md](../alert-host-sleep.md).
In summary:

1. **Every rule declares a class.** The annotation `sleep_class` is one of `staleness`, `rate`,
   `persistent` or `event`. It is an annotation, not a label, so fingerprints are unchanged.
2. **The class decides the protection.** `staleness` and `rate` rules carry a self-scrape gate sized
   to `for` and to the event window; `persistent` rules carry a bridge and no awake gate; `event`
   rules need nothing.
3. **Waivers are a closed list.** `sleep_waive` waives one check on one rule, only for the kinds
   `deadline` and `self-liveness`, and names the file and line that show the rule is correct.
   "Pre-existing" is not a waiver: it is fixed before the repo enables the check.
4. **Matching is on a parsed expression.** `alert-contract-check` gains a small pure-Python PromQL
   parser and the checks H1 to H8 (with `sleep` running them together), plus `x6` for the machine
   build.
5. **Repos consume it through a flake module.** `flakeModules.alert-host-sleep` produces
   `checks.<system>.alert-host-sleep`, separate from `flakeModules.alert-contract`.
6. **The machine build is the backstop.** X6 runs H1 (without a ceiling), H3 and H5 over every rule
   of the machine, in the alerting derivation of the repo that owns the observability stack.

## Consequences

- A new rule with no `sleep_class`, or with a gate that does not fit its `for` and window, fails its
  repo's check at build time instead of in review.
- Each repo fixes its pre-existing violations before enabling the check, so enabling is staged per
  repo. X6 is enabled last, because it runs the terminal repo's base and would otherwise fail a
  machine apply.
- Rules with a Loki datasource are outside the gate checks until Loki rules are native; the page
  records this as a known gap.
- The H4 sizing assumes Grafana's replay behaviour. Re-checking it after the port to native
  Prometheus evaluation is a follow-up.
- Accepting this ADR is the operator's call in review and gates nothing.
