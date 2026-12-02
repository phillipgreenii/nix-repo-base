package s

import (
	"os/exec"
	"sync"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "s"}, func() float64 {
		var wg sync.WaitGroup
		wg.Go(func() { _ = exec.Command("git", "fetch").Run() })
		return 0
	})
}
