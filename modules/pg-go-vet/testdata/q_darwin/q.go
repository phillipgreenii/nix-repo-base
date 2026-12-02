package q

import "github.com/prometheus/client_golang/prometheus"

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "q"}, func() float64 { return 1 })
}
