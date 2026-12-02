package a

import (
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

// Wrap returns a closure that calls the function it was given.
func Wrap(f func() error) func() float64 {
	return func() float64 {
		_ = f()
		return 0
	}
}

func slow() error { return exec.Command("git", "status").Run() }

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "x"}, Wrap(slow))
}
