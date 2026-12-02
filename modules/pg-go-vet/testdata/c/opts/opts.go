package opts

import "context"

type Options struct {
	Count func(ctx context.Context) int
}
