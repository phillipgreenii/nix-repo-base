package workspace

import (
	"context"
	"fmt"
	"io"
)

// UpgradeOptions configures Upgrade.
type UpgradeOptions struct {
	// Terminal overrides workspace.terminal for this invocation.
	Terminal string
	// ULLibDir is forwarded to Update (resolve once via ResolveULLibDir).
	ULLibDir string
	// InPlace forwards to Update.InPlace (legacy direct-on-main update phase).
	InPlace bool
	// AllowLowDisk is passed through to the apply phase.
	AllowLowDisk bool
}

// applyOptions is the apply phase's options.
func (o UpgradeOptions) applyOptions() ApplyOptions {
	return ApplyOptions{Terminal: o.Terminal, AllowLowDisk: o.AllowLowDisk}
}

// Upgrade runs Update followed by Apply. Equivalent to the bash one-liner
// `pn-workspace-update && pn-workspace-apply`. Apply progress is written to out.
func (ws *Workspace) Upgrade(ctx context.Context, out io.Writer, opts UpgradeOptions) error {
	if err := ws.Update(ctx, out, UpdateOptions{Terminal: opts.Terminal, Recreate: true, ULLibDir: opts.ULLibDir, InPlace: opts.InPlace}); err != nil {
		return fmt.Errorf("upgrade: update: %w", err)
	}
	if err := ws.Apply(ctx, out, opts.applyOptions()); err != nil {
		return fmt.Errorf("upgrade: apply: %w", err)
	}
	return nil
}
