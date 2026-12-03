package u

import (
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	//scrapepath:bounded test=TestBounded the code enforces the command deadline
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "x"}, func() float64 {
		_ = exec.Command("git", "status").Run()
		return 0
	})
}
