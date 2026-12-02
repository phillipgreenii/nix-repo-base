// Package cmdrun is a stub of github.com/phillipgreenii/x/cmdrun for the
// pg-go-vet fixtures: only the names the checker keys on.
package cmdrun

import "context"

type Call struct {
	Name string
	Args []string
}

type Result struct{ Code int }

type Runner func(ctx context.Context, c Call) Result

func Exec(ctx context.Context, c Call) Result { return Result{} }
