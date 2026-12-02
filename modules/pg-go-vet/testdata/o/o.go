package o

import (
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	//scrapepath:bounded test=TestBounded
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "x"}, func() float64 {
		_ = exec.Command("git", "status").Run()
		return 0
	})
}
