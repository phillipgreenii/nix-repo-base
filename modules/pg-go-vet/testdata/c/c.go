package c

import (
	"context"
	"os/exec"

	"fixture/c/db"
	"fixture/c/opts"
	"fixture/c/src"

	"go.opentelemetry.io/otel/metric"
)

func Build(o opts.Options) src.Sources { return src.Sources{Count: o.Count} }

func Register(o opts.Options) {
	s := Build(o)
	metric.WithInt64Callback(func(ctx context.Context, obs metric.Int64Observer) error {
		_ = s.Count(ctx)
		return nil
	})
}

func Main() { Register(opts.Options{Count: db.Count}) }

// decoy has the same signature and is address-taken, but nothing wires it into
// Options.Count: a CHA-only graph would add it, VTA does not.
func decoy(ctx context.Context) int {
	_ = exec.Command("sleep", "1").Run()
	return 0
}

var Decoys = []func(ctx context.Context) int{decoy}
