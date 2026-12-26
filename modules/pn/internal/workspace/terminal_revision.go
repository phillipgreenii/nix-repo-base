package workspace

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
)

// terminalRevisionInput is the root input name a terminal flake declares to ask
// pn for its own commit. It is a contract with the terminal: when the sibling
// --override-input flags change the terminal's effective lock, nix drops
// self.rev of a clean terminal repo, so the terminal reads
// inputs.pn-terminal-revision.rev as a fallback after self.rev / self.dirtyRev.
const terminalRevisionInput = "pn-terminal-revision"

// terminalDeclaresRevisionInput reports whether the flake.lock in nixDir has a
// root input named terminalRevisionInput. A missing flake.lock is "no".
func terminalDeclaresRevisionInput(nixDir string) (bool, error) {
	data, err := os.ReadFile(filepath.Join(nixDir, "flake.lock"))
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var fl flakeLockNodes
	if err := json.Unmarshal(data, &fl); err != nil {
		return false, fmt.Errorf("parse flake.lock: %w", err)
	}
	rootKey := fl.Root
	if rootKey == "" {
		rootKey = "root"
	}
	_, ok := fl.Nodes[rootKey].Inputs[terminalRevisionInput]
	return ok, nil
}

// terminalRevisionArgs returns the one extra `--override-input` triple that pins
// the terminal's pn-terminal-revision input to the terminal repo at its own HEAD,
// or nil when the terminal does not declare the input. A failure to read the lock
// or HEAD yields nil and one warning on out: the build never fails for it. The
// result is NOT part of resolvedOverrides (it is not a sibling repo, and that
// slice is what apply records as "repos this apply overrode").
func (ws *Workspace) terminalRevisionArgs(ctx context.Context, out io.Writer, terminalRepoDir, terminalNixDir string) []string {
	declared, err := terminalDeclaresRevisionInput(terminalNixDir)
	if err != nil {
		fmt.Fprintf(out, "pn: warning: not pinning %s: %v\n", terminalRevisionInput, err)
		return nil
	}
	if !declared {
		return nil
	}
	res, err := ws.runner.Run(ctx, "git", []string{"-C", terminalRepoDir, "rev-parse", "HEAD"}, exec.RunOptions{})
	sha := strings.TrimSpace(string(res.Stdout))
	if err != nil || sha == "" {
		fmt.Fprintf(out, "pn: warning: not pinning %s: cannot read HEAD of %s\n", terminalRevisionInput, terminalRepoDir)
		return nil
	}
	return []string{"--override-input", terminalRevisionInput, pureRef(terminalRepoDir, sha)}
}
