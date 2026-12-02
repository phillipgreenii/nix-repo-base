package q2

import "github.com/prometheus/client_golang/prometheus"

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "q2"}, func() float64 { return 1 })
}
