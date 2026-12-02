package t

import (
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

type Src struct{ read func() float64 }

func cached() float64 { return 1 }

func direct() float64 {
	_ = exec.Command("git", "status").Run()
	return 0
}

// serve wires the cached reader; batch wires the direct reader into the same
// field, and field flow ignores which command did.
func serve() *Src { return &Src{read: cached} }
func batch() *Src { return &Src{read: direct} }

func Register(s *Src) {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "t"}, func() float64 { return s.read() })
}
