package m

import (
	"os/exec"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	//scrapepath:offpath test=TestMissing only the background builder collects this
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "x"}, func() float64 {
		_ = exec.Command("git", "status").Run()
		return 0
	})
}
