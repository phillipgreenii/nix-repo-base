package p

import "github.com/prometheus/client_golang/prometheus"

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "p"}, func() float64 { return 1 })
}
