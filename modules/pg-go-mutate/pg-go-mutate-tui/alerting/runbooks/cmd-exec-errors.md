# pg-go-mutate-tui command execution errors

## What it means

`pg_go_mutate_tui_command_execution_total{outcome="error"}` rose in the last 15 minutes and stayed risen for 5 minutes (`pg-go-mutate-tui-cmd-exec-errors`, warning): the TUI recorded a command-execution error, meaning the `pg-go-mutate` binary could not be started or exited abnormally. Mutation runs the TUI queues are not running.

## Where to check

- Read the TUI's state directory and its log for the failing command line and the error text.
- Run `pg-go-mutate --help` in the same shell the TUI was started from to see whether the binary starts at all.
- Check `which pg-go-mutate` against the `PATH` the TUI sees.

## Possible causes

- The `pg-go-mutate` binary is missing from the TUI's `PATH`, or a half-applied rebuild left it unrunnable.
- The binary crashed or was killed mid-run (out of memory, a signal, a disk-full condition under the state directory).
- The TUI was started with a changed configuration pointing at a command that does not exist.

## Not caused by

An idle period between TUI sessions or a host sleep: the TUI serves `/metrics` only while it runs, an empty result is quiet, and the rule is gated on Prometheus scraping itself.

## Resolution

Fix the cause the log names (restore the binary on the `PATH`, free disk space, correct the configuration), then restart the failed run from the TUI. The alert resolves once the 15 minute window holds no new error.
