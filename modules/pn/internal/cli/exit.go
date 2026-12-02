package cli

import (
	"errors"
	"fmt"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/workspace"
)

// ExitCodeError carries a process exit code up to main(). cobra only
// propagates an error, not a code, so commands that need a specific
// non-1 exit (e.g. doctor's 0/1/2) return this.
type ExitCodeError struct {
	Code int
	// Msg, when non-empty, is printed to stderr by main(); usually empty
	// because the command already rendered its own output.
	Msg string
}

func (e ExitCodeError) Error() string {
	if e.Msg != "" {
		return e.Msg
	}
	return fmt.Sprintf("exit code %d", e.Code)
}

// ExitCode maps an error to a process exit code: 0 for nil, the carried
// code for an ExitCodeError, the failed subprocess's own code for a
// CommandError, exec.ToolNotFoundExitCode for a ToolNotFoundError,
// workspace.LockBusyExitCode for a LockBusyError,
// workspace.CheckFailedExitCode for a CheckFailedError, and 1 for any other error.
func ExitCode(err error) int {
	if err == nil {
		return 0
	}
	var ec ExitCodeError
	if errors.As(err, &ec) {
		return ec.Code
	}
	// A wrapped subprocess failure should propagate the child's own non-zero
	// exit code rather than collapsing every failure to 1 (bead pg2-x3r0a).
	// A tool pn could not find before launching anything has its own status,
	// distinct from the 127 a shell would report (bead pg2-sdbhh4.12).
	if exec.IsToolNotFound(err) {
		return exec.ToolNotFoundExitCode
	}
	// A build/apply that found the single-flight lock held (bead pg2-sdbhh4.11).
	var lb *workspace.LockBusyError
	if errors.As(err, &lb) {
		return workspace.LockBusyExitCode
	}
	// A check that ran and reported failures (bead pg2-wrujsm): 1 stays the
	// generic, unplanned error.
	// A build/apply refused for lack of free space on the store volume: it did not
	// run (bead-free: see diskguard.go). 73, not 75, because waiting cannot fix it.
	var dh *workspace.DiskHeadroomError
	if errors.As(err, &dh) {
		return workspace.DiskHeadroomExitCode
	}
	var cf *workspace.CheckFailedError
	if errors.As(err, &cf) {
		return workspace.CheckFailedExitCode
	}
	var ce *exec.CommandError
	if errors.As(err, &ce) && ce.Result.ExitCode != 0 {
		return ce.Result.ExitCode
	}
	return 1
}
