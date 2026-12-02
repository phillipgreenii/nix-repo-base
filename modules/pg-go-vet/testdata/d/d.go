package d

import (
	"context"

	"github.com/phillipgreenii/x/cmdrun"
	"github.com/prometheus/client_golang/prometheus"
)

type C struct{ run cmdrun.Runner }

func (c *C) Describe(ch chan<- *prometheus.Desc) {}

func (c *C) Collect(ch chan<- prometheus.Metric) {
	c.run(context.Background(), cmdrun.Call{Name: "git"})
}
