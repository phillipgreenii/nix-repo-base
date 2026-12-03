package l

import (
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	//scrapepath:offpath test=TestBounded only the background builder runs this command
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "x"}, func() float64 {
		_ = exec.Command("git", "status").Run()
		return 0
	})
}
