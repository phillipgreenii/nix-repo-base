package k

import (
	"os"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "k"}, func() float64 {
		if _, err := os.Stat("/etc/hosts"); err != nil {
			return 0
		}
		return 1
	})
}
