module fixture/q_tagged

go 1.26

require (
	github.com/phillipgreenii/x v0.0.0
	github.com/prometheus/client_golang v0.0.0
	go.opentelemetry.io/otel/metric v0.0.0
)

replace (
	github.com/phillipgreenii/x => ../stubs/x
	github.com/prometheus/client_golang => ../stubs/prometheus
	go.opentelemetry.io/otel/metric => ../stubs/otelmetric
)
