package cli

import (
	"bytes"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/store"
)

func TestStoreAudit_HasFullFlag(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "audit", "--help"})
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(buf.Bytes(), []byte("--full")) {
		t.Fatalf("audit --help missing --full:\n%s", buf.String())
	}
}

func TestStoreDeepClean_HasFlags(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "deepclean", "--help"})
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"--dry-run", "--keep-since", "--keep", "--yes"} {
		if !bytes.Contains(buf.Bytes(), []byte(f)) {
			t.Errorf("deepclean --help missing %s", f)
		}
	}
}

// TestStoreDeepClean_HelpDocumentsPostGCKeys guards that the post-GC store.toml
// keys (bead pg2-rvw5m) are documented in `pn store deepclean --help`.
func TestStoreDeepClean_HelpDocumentsPostGCKeys(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "deepclean", "--help"})
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"post_gc_clear_dirs", "post_gc_commands"} {
		if !bytes.Contains(buf.Bytes(), []byte(k)) {
			t.Errorf("deepclean --help missing %s", k)
		}
	}
}

// TestStoreHelp_DocumentsDevboxFloxToggles guards that the devbox and flox
// store.toml keys are named in the store, audit and deepclean help.
func TestStoreHelp_DocumentsDevboxFloxToggles(t *testing.T) {
	for _, args := range [][]string{{"store", "--help"}, {"store", "audit", "--help"}, {"store", "deepclean", "--help"}} {
		root := newRootCmd("1.0.0")
		root.SetArgs(args)
		var buf bytes.Buffer
		root.SetOut(&buf)
		root.SetErr(&buf)
		if err := root.Execute(); err != nil {
			t.Fatal(err)
		}
		for _, k := range []string{"devbox", "flox"} {
			if !bytes.Contains(buf.Bytes(), []byte(k)) {
				t.Errorf("%v missing %s", args, k)
			}
		}
	}
}

// TestConfirmDeepClean exercises the confirmation gate (bead pg2-w0y8u) without
// touching the real runner: a dry run or --yes proceeds; a non-interactive run
// without --yes is refused; an interactive run honors the y/N answer.
func TestConfirmDeepClean(t *testing.T) {
	cases := []struct {
		name          string
		dryRun, yes   bool
		interactive   bool
		input         string
		wantProceed   bool
		wantErr       bool
		wantAbortHint bool // error text should point at --yes
	}{
		{name: "dry run proceeds without prompt", dryRun: true, wantProceed: true},
		{name: "--yes proceeds without prompt", yes: true, wantProceed: true},
		{name: "non-interactive without --yes is refused", interactive: false, wantErr: true, wantAbortHint: true},
		{name: "interactive yes", interactive: true, input: "y\n", wantProceed: true},
		{name: "interactive full yes", interactive: true, input: "YES\n", wantProceed: true},
		{name: "interactive no", interactive: true, input: "n\n", wantProceed: false},
		{name: "interactive empty defaults to no", interactive: true, input: "\n", wantProceed: false},
		{name: "interactive EOF is no", interactive: true, input: "", wantProceed: false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var errOut bytes.Buffer
			proceed, err := confirmDeepClean(strings.NewReader(c.input), &errOut, c.dryRun, c.yes, c.interactive)
			if (err != nil) != c.wantErr {
				t.Fatalf("err = %v, wantErr = %v", err, c.wantErr)
			}
			if c.wantAbortHint && (err == nil || !strings.Contains(err.Error(), "--yes")) {
				t.Errorf("refusal error should mention --yes; got %v", err)
			}
			if proceed != c.wantProceed {
				t.Errorf("proceed = %v, want %v", proceed, c.wantProceed)
			}
		})
	}
}

// TestReadYes covers the affirmative parsing directly.
func TestReadYes(t *testing.T) {
	for in, want := range map[string]bool{
		"y\n": true, "Y\n": true, "yes\n": true, "  Yes  \n": true,
		"n\n": false, "no\n": false, "": false, "maybe\n": false,
	} {
		if got := readYes(strings.NewReader(in)); got != want {
			t.Errorf("readYes(%q) = %v, want %v", in, got, want)
		}
	}
}

// TestStoreDeepClean_RejectsPositionalArgs verifies cobra.NoArgs rejects a
// stray positional argument before RunE (and the real runner) can run.
func TestStoreDeepClean_RejectsPositionalArgs(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "deepclean", "unexpected"})
	root.SilenceErrors = true
	root.SilenceUsage = true
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err == nil {
		t.Fatal("expected error for unexpected positional arg to `store deepclean`")
	}
}

// TestStoreAudit_RejectsPositionalArgs verifies cobra.NoArgs on `store audit`.
func TestStoreAudit_RejectsPositionalArgs(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "audit", "unexpected"})
	root.SilenceErrors = true
	root.SilenceUsage = true
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err == nil {
		t.Fatal("expected error for unexpected positional arg to `store audit`")
	}
}

// TestStoreDeepClean_NonInteractiveRefused verifies that a bare `store
// deepclean` in a non-interactive session (as under `go test`) is refused
// before the real runner is constructed, so no privileged command runs.
func TestStoreDeepClean_NonInteractiveRefused(t *testing.T) {
	orig := isInteractive
	isInteractive = func() bool { return false }
	t.Cleanup(func() { isInteractive = orig })

	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "deepclean"})
	root.SilenceErrors = true
	root.SilenceUsage = true
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	err := root.Execute()
	if err == nil {
		t.Fatal("expected non-interactive deepclean without --yes to be refused")
	}
	if !strings.Contains(err.Error(), "--yes") {
		t.Errorf("refusal should mention --yes; got %v", err)
	}
}

// TestStoreDeepClean_HelpDocumentsOptimiseGate guards that --optimise, --force
// and the idle gate are documented in `pn store deepclean --help`.
func TestStoreDeepClean_HelpDocumentsOptimiseGate(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "deepclean", "--help"})
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"--optimise", "--force", "AC power", "load average", "75", "optimise_min_free_gb", "taskpolicy -b"} {
		if !strings.Contains(buf.String(), k) {
			t.Errorf("deepclean --help missing %q", k)
		}
	}
}

func TestStoreOptimise_Help(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "optimise", "--help"})
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"--force", "no sudo", "AC power", "75", "optimise_min_free_gb"} {
		if !strings.Contains(buf.String(), k) {
			t.Errorf("optimise --help missing %q", k)
		}
	}
}

func TestStoreOptimise_RejectsPositionalArgs(t *testing.T) {
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "optimise", "unexpected"})
	root.SilenceErrors = true
	root.SilenceUsage = true
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	if err := root.Execute(); err == nil {
		t.Fatal("expected error for unexpected positional arg to `store optimise`")
	}
}

// A skipped optimise maps to exit 75; a denied sudo in deepclean's GC (a
// wrapped sudo exit 1) maps to exit 1, never 0 and never 75.
func TestStoreOptimise_ExitCodes(t *testing.T) {
	if got := ExitCode(ExitCodeError{Code: store.OptimiseSkippedExitCode}); got != 75 {
		t.Errorf("skip exit = %d, want 75", got)
	}
	denied := fmt.Errorf("nix-store --gc: %w", &exec.CommandError{Name: "sudo", Result: exec.Result{ExitCode: 1}})
	if got := ExitCode(denied); got != 1 {
		t.Errorf("denied sudo exit = %d, want 1", got)
	}
}

// withStdin points os.Stdin at path for the test.
func withStdin(t *testing.T, path string) {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	orig := os.Stdin
	os.Stdin = f
	t.Cleanup(func() { os.Stdin = orig; _ = f.Close() })
}

// /dev/null is a character device but not a terminal: the old ModeCharDevice
// predicate reported it interactive.
func TestIsInteractive_DevNullIsNot(t *testing.T) {
	withStdin(t, os.DevNull)
	if isInteractive() {
		t.Fatal("isInteractive() = true for /dev/null stdin")
	}
}

func TestIsInteractive_FollowsTerminalCheck(t *testing.T) {
	orig := stdinIsTerminal
	t.Cleanup(func() { stdinIsTerminal = orig })
	for _, want := range []bool{true, false} {
		stdinIsTerminal = func() bool { return want }
		if got := isInteractive(); got != want {
			t.Errorf("isInteractive() = %v with terminal=%v", got, want)
		}
	}
}

// Caller: `store deepclean` refuses a bare run when stdin is /dev/null.
func TestStoreDeepClean_DevNullStdinRefused(t *testing.T) {
	withStdin(t, os.DevNull)
	root := newRootCmd("1.0.0")
	root.SetArgs([]string{"store", "deepclean"})
	root.SilenceErrors = true
	root.SilenceUsage = true
	var buf bytes.Buffer
	root.SetOut(&buf)
	root.SetErr(&buf)
	err := root.Execute()
	if err == nil || !strings.Contains(err.Error(), "--yes") {
		t.Fatalf("expected refusal mentioning --yes, got %v", err)
	}
}

// Caller: `workspace init` hook detection prompts only on a real terminal.
func TestInitHookConfirmer(t *testing.T) {
	withStdin(t, os.DevNull)
	if initHookConfirmer(strings.NewReader("y\n")) != nil {
		t.Error("/dev/null stdin must take the advisory (no prompt) path")
	}
	orig := stdinIsTerminal
	stdinIsTerminal = func() bool { return true }
	t.Cleanup(func() { stdinIsTerminal = orig })
	c := initHookConfirmer(strings.NewReader("y\n"))
	if c == nil || !c("repo") {
		t.Error("terminal stdin must prompt and accept y")
	}
}
