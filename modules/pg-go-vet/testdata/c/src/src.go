package src

import "context"

type Sources struct {
	Count func(ctx context.Context) int
}
