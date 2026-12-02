package h2

import (
	"context"
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

type C struct{ ctx context.Context }

func (c *C) Describe(ch chan<- *prometheus.Desc) {}

func (c *C) Collect(ch chan<- prometheus.Metric) {
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = exec.CommandContext(c.ctx, "git", "worktree", "list").Run()
	}()
	select {
	case <-done:
	case <-c.ctx.Done():
	}
}
