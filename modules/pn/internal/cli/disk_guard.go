package cli

import (
	"fmt"
	"io"
	"os"

	"github.com/spf13/cobra"
	"golang.org/x/sys/unix"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/workspace"
)

// fileIsTerminal reports whether f is a real terminal (a tty ioctl succeeds). It
// is NOT the ModeCharDevice test of isInteractive: /dev/null is a character
// device, and an agent's stdin often is /dev/null.
func fileIsTerminal(f *os.File) bool {
	_, err := unix.IoctlGetTermios(int(f.Fd()), ioctlReadTermios) //nolint:gosec // fd fits an int
	return err == nil
}

// stdinIsTerminal is a package var so tests can stand in for a terminal.
var stdinIsTerminal = func() bool { return fileIsTerminal(os.Stdin) }

const allowLowDiskHelp = `

Disk headroom: before it starts, a build or apply that would rebuild checks that
the nix store volume has the floor plus a growth allowance free (see
~/.config/pn/rebuild.toml). When it does not, the run exits 73 and builds nothing:
free space first and re-run; do not retry in a loop. --allow-low-disk is for an
operator at a terminal only: it asks for confirmation (default No) before
proceeding anyway, and is a usage error (exit 2) when stdin is not a terminal.`

const allowLowDiskFlagHelp = "operator only: after a confirmation prompt, proceed although the disk headroom check refused (needs a terminal)"

// requireTerminalForAllowLowDisk is the pre-run check of --allow-low-disk: no
// hook and no verb runs when stdin is not a real terminal.
func requireTerminalForAllowLowDisk(allow bool) error {
	if allow && !stdinIsTerminal() {
		return ExitCodeError{Code: 2, Msg: "--allow-low-disk needs an interactive terminal (an operator decision); agents must free space, park or escalate"}
	}
	return nil
}

// installDiskConfirm gives the workspace the y/N prompt used when the guard
// would refuse a run started with --allow-low-disk. End of input is No.
func installDiskConfirm(cmd *cobra.Command, w *workspace.Workspace) {
	in, errOut := cmd.InOrStdin(), cmd.ErrOrStderr()
	w.SetDiskConfirm(func(e *workspace.DiskHeadroomError) bool { return confirmLowDisk(in, errOut, e) })
}

func confirmLowDisk(in io.Reader, errOut io.Writer, e *workspace.DiskHeadroomError) bool {
	fmt.Fprintln(errOut, e.Error())
	fmt.Fprint(errOut, "Proceed anyway? [y/N]: ")
	return readYes(in)
}

// loadDiskGuardConfig reads rebuild.toml, warning on stderr.
func loadDiskGuardConfig() workspace.DiskGuardConfig {
	return workspace.LoadDiskGuardConfig(workspace.RebuildConfigPath(), os.Stderr)
}
