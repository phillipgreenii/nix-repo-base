# ADR-0048: Scrape handlers and gauge callbacks serve cached values

**Date:** 2026-12-02
**Status:** Proposed
**Deciders:** Phillip Green II (approval pending; written by Claude)

## Context

A scrape handler or gauge callback that waits on a lock a background builder holds hangs the scrape
for as long as the builder collects. Several daemons did this: the scrape path called a collector that
took the same mutex the poller held during a slow collection. The scraper times out, the series goes
stale, and nothing in the daemon says why.

A bounded wait (a deadline on the collection) was first allowed as a second safe class. The operator
ruled it out on 2026-12-03 (Phillip, interactive session, verbatim): "i thought this came up before.
exporters should not tie the retrieval of the exported information to the promtheus call. they
should be independent so things like this don't happen." A bounded scrape still misses its deadline
under host load, and the series go missing; the pg-gwm exporter showed it.

## Decision

1. A scrape-path function is cached or it is not allowed. Collection work never runs on the scrape
   or callback path: the handler or callback only reads a snapshot a background pass already built.
   A deadline-bounded wait is allowed only inside that background pass, never on the request path.
   The `//scrapepath:bounded` directive is retired: it is reported as invalid and suppresses
   nothing. `//scrapepath:offpath` stays for a root only a background builder ever runs. The
   checker has no sink-free "bounded wait" to excuse: a plain channel wait or timeout is not a
   slow sink, so it needs no directive. See [Go daemons](../go-daemons.md#metrics-path-requirements)
   for the classes, the directive grammar and the per-root `scrapetest` requirement.
2. Daemons use `scrapesnap.Poller` and publish its freshness series.
3. OpenTelemetry push callbacks are held to the same rule as scrape handlers.
4. The checker is a standalone `go/packages` plus VTA tool (`pg-go-vet`), not a `go vet -vettool`
   unitchecker, because the rule needs whole-program call-graph reachability.
5. The second rule (a `scrapetest` test) applies per root package.
6. `mkGoLint` defaults `checkTools` to `[ pgGoVet ]`, so every module's lint check runs the checker
   with no opt-in. `checkTools = [ ]` is reserved for the checker's own fixture test.
7. support-apps gains a commit and pre-land hook, because CI sees its darwin lint checks only after a
   local land.
8. The `scrapetest` helper must not run inside a `testing/synctest` bubble (see
   [Go convention for time in tests](../go-testing-time.md)).

## Consequences

- Every Go module that builds with `mkGoLint` is checked on its next base bump; violations fail lint
  until fixed or covered by a valid directive.
- The Poller's own timing tests still use `synctest`; only the scrape helper is excluded.
