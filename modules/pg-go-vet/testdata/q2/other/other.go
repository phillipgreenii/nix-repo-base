package other

import "github.com/prometheus/client_golang/prometheus"

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "other"}, func() float64 { return 1 })
}
