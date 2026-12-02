package b

import (
	"context"
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

type Tabs struct {
	list func(ctx context.Context) ([]byte, error)
}

func New(list func(ctx context.Context) ([]byte, error)) *Tabs { return &Tabs{list: list} }

func (t *Tabs) Get(ctx context.Context) int {
	b, _ := t.list(ctx)
	return len(b)
}

func (t *Tabs) Describe(ch chan<- *prometheus.Desc) {}

func (t *Tabs) Collect(ch chan<- prometheus.Metric) { t.Get(context.Background()) }

func real(ctx context.Context) ([]byte, error) {
	return exec.CommandContext(ctx, "osascript").Output()
}

func Wire() *Tabs { return New(real) }
