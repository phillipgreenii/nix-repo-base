// Package prometheus is a stub of github.com/prometheus/client_golang/prometheus.
package prometheus

type Metric interface{ Desc() *Desc }

type Desc struct{}

type Collector interface {
	Describe(chan<- *Desc)
	Collect(chan<- Metric)
}

type (
	GaugeOpts   struct{ Name string }
	CounterOpts struct{ Name string }
	UntypedOpts struct{ Name string }
)

type GaugeFunc interface{ Metric }

func NewGaugeFunc(opts GaugeOpts, function func() float64) GaugeFunc     { return nil }
func NewCounterFunc(opts CounterOpts, function func() float64) GaugeFunc { return nil }
func NewUntypedFunc(opts UntypedOpts, function func() float64) GaugeFunc { return nil }
