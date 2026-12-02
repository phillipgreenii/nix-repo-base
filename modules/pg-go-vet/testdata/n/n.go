package n

import "github.com/prometheus/client_golang/prometheus"

func Register() {
	//scrapepath:bounded test=TestBounded nothing here blocks any more
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "x"}, func() float64 { return 1 })
}
