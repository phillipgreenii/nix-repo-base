// Package metric is a stub of go.opentelemetry.io/otel/metric.
package metric

import "context"

type (
	Int64Observer   interface{}
	Float64Observer interface{}
	Observer        interface{}
	Observable      interface{}
	Registration    interface{}
)

type (
	Int64Callback   func(context.Context, Int64Observer) error
	Float64Callback func(context.Context, Float64Observer) error
	Callback        func(context.Context, Observer) error
)

type (
	Int64ObserverOption   interface{}
	Float64ObserverOption interface{}
)

func WithInt64Callback(c Int64Callback) Int64ObserverOption       { return nil }
func WithFloat64Callback(c Float64Callback) Float64ObserverOption { return nil }

type Meter interface {
	RegisterCallback(f Callback, instruments ...Observable) (Registration, error)
}
