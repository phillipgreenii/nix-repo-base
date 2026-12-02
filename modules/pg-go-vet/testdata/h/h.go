package h

import (
	"os/exec"
	"time"

	"github.com/prometheus/client_golang/prometheus"
)

func refresh() {
	for {
		_ = exec.Command("git", "status").Run()
		time.Sleep(time.Minute)
	}
}

type C struct{}

func (c *C) Describe(ch chan<- *prometheus.Desc) {}

func (c *C) Collect(ch chan<- prometheus.Metric) {
	go refresh()
}
