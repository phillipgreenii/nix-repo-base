package f

import (
	"context"
	"net/http"

	"go.opentelemetry.io/otel/metric"
)

func Register() {
	metric.WithInt64Callback(func(ctx context.Context, o metric.Int64Observer) error {
		_, err := http.Get("http://example.invalid/")
		return err
	})
}
