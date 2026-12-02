package cli

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/trust"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/workspace"
)

const guardGi = uint64(1) << 30

func TestStdinIsTerminal_DevNullIsNot(t *testing.T) {
	f, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	if fileIsTerminal(f) {
		t.Error("/dev/null is a character device but not a terminal")
	}
}

// guardCLI wires `workspace build/apply/upgrade` to a fake-runner workspace whose
// disk guard sees `free` bytes. It returns the runner (to see what ran) and a
// runner of cobra commands with the given stdin.
type guardCLI struct {
	fr    *exec.FakeRunner
	opens int
	free  uint64
}

func newGuardCLI(t *testing.T, free uint64) *guardCLI {
	t.Helper()
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "leaf"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "leaf", "flake.nix"), []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, workspace.ConfigFileName), []byte(`
[workspace]
terminal = "leaf"
build_command = "fakebuild {terminal_nix_dir}"

[repos.leaf]
url = "github:owner/leaf"
`), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("XDG_STATE_HOME", t.TempDir())
	t.Setenv("XDG_DATA_HOME", t.TempDir())
	if err := trust.Allow(root); err != nil {
		t.Fatal(err)
	}
	g := &guardCLI{fr: exec.NewFakeRunner(), free: free}
	g.fr.AddResponse("nix", []string{"eval", "--expr", "true"}, exec.Result{}, nil)
	g.fr.AddResponse("fakebuild", []string{filepath.Join(root, "leaf")}, exec.Result{}, nil)
	orig := openWorkspace
	t.Cleanup(func() { openWorkspace = orig })
	openWorkspace = func() (*workspace.Workspace, error) {
		g.opens++
		w, err := workspace.Open(root, g.fr)
		if err != nil {
			return nil, err
		}
		cfg := workspace.DefaultDiskGuardConfig()
		cfg.FreeBytes = func(string) (uint64, error) { return g.free, nil }
		w.EnableDiskGuard(cfg)
		return w, nil
	}
	return g
}

func (g *guardCLI) ran(name string) bool {
	for _, c := range g.fr.Calls() {
		if c.Name == name {
			return true
		}
	}
	return false
}

func runWithStdin(t *testing.T, stdin string, args ...string) (stdout, stderr string, err error) {
	t.Helper()
	var outBuf, errBuf bytes.Buffer
	root := newRootCmd("20260101-test000")
	root.SilenceErrors = true
	root.SilenceUsage = true
	root.SetOut(&outBuf)
	root.SetErr(&errBuf)
	root.SetIn(strings.NewReader(stdin))
	root.SetArgs(append([]string{"workspace"}, args...))
	err = root.Execute()
	return outBuf.String(), errBuf.String(), err
}

func setTerminal(t *testing.T, is bool) {
	t.Helper()
	orig := stdinIsTerminal
	stdinIsTerminal = func() bool { return is }
	t.Cleanup(func() { stdinIsTerminal = orig })
}

func TestAllowLowDisk_NonTerminalIsUsageError(t *testing.T) {
	setTerminal(t, false)
	g := newGuardCLI(t, 8*guardGi)
	for _, verb := range []string{"build", "apply", "upgrade"} {
		_, _, err := runWithStdin(t, "y\n", verb, "--allow-low-disk")
		if got := ExitCode(err); got != 2 {
			t.Errorf("%s: exit = %d (err %v), want 2", verb, got, err)
		}
	}
	if g.opens != 0 || g.ran("fakebuild") {
		t.Errorf("no hook or verb may run: opens=%d", g.opens)
	}
}

func TestAllowLowDisk_ConfirmYesRecordsOverride(t *testing.T) {
	setTerminal(t, true)
	t.Setenv("XDG_STATE_HOME", t.TempDir())
	g := newGuardCLI(t, 8*guardGi)
	_, errOut, err := runWithStdin(t, "y\n", "build", "--allow-low-disk")
	if err != nil {
		t.Fatalf("err = %v", err)
	}
	if !g.ran("fakebuild") || !strings.Contains(errOut, "Proceed anyway? [y/N]") {
		t.Errorf("ran=%v stderr=%q", g.ran("fakebuild"), errOut)
	}
	logs, _ := filepath.Glob(filepath.Join(os.Getenv("XDG_STATE_HOME"), "pn", "apply-logs", "build-*.log"))
	if len(logs) != 1 {
		t.Fatalf("logs = %v", logs)
	}
	data, _ := os.ReadFile(logs[0])
	if !strings.Contains(string(data), "verdict=overridden") {
		t.Errorf("trailer lacks verdict=overridden:\n%s", data)
	}
}

func TestAllowLowDisk_EOFKeepsRefusal(t *testing.T) {
	setTerminal(t, true)
	g := newGuardCLI(t, 8*guardGi)
	_, _, err := runWithStdin(t, "", "build", "--allow-low-disk")
	if got := ExitCode(err); got != 73 {
		t.Errorf("exit = %d (err %v), want 73", got, err)
	}
	if g.ran("fakebuild") {
		t.Error("build must not run")
	}
}

func TestAllowLowDisk_NotAskedWhenHeadroomOK(t *testing.T) {
	setTerminal(t, true)
	g := newGuardCLI(t, 100*guardGi)
	_, errOut, err := runWithStdin(t, "", "build", "--allow-low-disk")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(errOut, "Proceed anyway") || !g.ran("fakebuild") {
		t.Errorf("must not prompt when headroom is fine: %q", errOut)
	}
}

func TestExitCode_DiskHeadroomIsDistinct(t *testing.T) {
	e := &workspace.DiskHeadroomError{Verb: "build"}
	if got := ExitCode(e); got != 73 {
		t.Errorf("direct = %d", got)
	}
	if got := ExitCode(errors.Join(errors.New("x"), e)); got != 73 {
		t.Errorf("joined = %d", got)
	}
	if got := ExitCode(wrapUpgrade(e)); got != 73 {
		t.Errorf("wrapped by upgrade = %d", got)
	}
	if workspace.DiskHeadroomExitCode == workspace.LockBusyExitCode {
		t.Error("73 must differ from the lock-busy code")
	}
}

func wrapUpgrade(err error) error { return &wrapped{err} }

type wrapped struct{ err error }

func (w *wrapped) Error() string { return "upgrade: apply: " + w.err.Error() }
func (w *wrapped) Unwrap() error { return w.err }

func TestBuildApplyHelp_DocumentsDiskGuard(t *testing.T) {
	for _, verb := range []string{"build", "apply", "upgrade"} {
		out, _, err := runWithStdin(t, "", verb, "--help")
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out, "73") || !strings.Contains(out, "--allow-low-disk") {
			t.Errorf("%s help must name exit 73 and --allow-low-disk:\n%s", verb, out)
		}
	}
}

func TestOpenWorkspaceRoot_EnablesDiskGuard(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, workspace.ConfigFileName), []byte("[workspace]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	// openWorkspaceRoot exports these; t.Setenv restores the previous values.
	t.Setenv("PN_WORKSPACE_ROOT", "")
	t.Setenv("WORKSPACE_ROOT", "")
	w, err := openWorkspaceRoot(root)
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	if !w.DiskGuardEnabled() {
		t.Error("production must enable the disk guard")
	}
}
