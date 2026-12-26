package workspace

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
)

const trSHA = "0123456789abcdef0123456789abcdef01234567"

// lockWithInputs is a flake.lock whose root declares the named inputs.
func lockWithInputs(names ...string) string {
	var in, nodes []string
	for _, n := range names {
		in = append(in, `"`+n+`": "`+n+`"`)
		nodes = append(nodes, `"`+n+`": {"locked": {"rev": "abc", "type": "git"}}`)
	}
	nodes = append(nodes, `"root": {"inputs": {`+strings.Join(in, ",")+`}}`)
	return `{"nodes": {` + strings.Join(nodes, ",") + `}, "root": "root", "version": 7}`
}

type trEnv struct {
	root string
	fake *exec.FakeRunner
	w    *Workspace
}

// newTREnv is a one-repo workspace (terminal "leaf") whose flake.lock holds lock
// ("" = none). gitHead scripts `git -C <leafDir> rev-parse HEAD`; a nil gitErr
// with sha "" scripts an empty answer.
func newTREnv(t *testing.T, lock string) *trEnv {
	t.Helper()
	root := t.TempDir()
	leaf := mkRepoDir(t, root, "leaf")
	if lock != "" {
		writeFile(t, filepath.Join(leaf, "flake.lock"), lock)
	}
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), `
[workspace]
terminal = "leaf"

[repos.leaf]
url = "github:owner/leaf"
`)
	f := exec.NewFakeRunner()
	w, err := Open(root, f)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	return &trEnv{root: root, fake: f, w: w}
}

func (e *trEnv) head(dir, sha string, err error) {
	e.fake.AddResponse("git", []string{"-C", dir, "rev-parse", "HEAD"}, exec.Result{Stdout: []byte(sha + "\n")}, err)
}

func (e *trEnv) dryRun(t *testing.T, opts BuildOptions) string {
	t.Helper()
	opts.ShowNixCommandsOnly = true
	opts.Builder = "darwin-rebuild"
	var out bytes.Buffer
	if err := e.w.Build(context.Background(), &out, opts); err != nil {
		t.Fatalf("Build: %v\n%s", err, out.String())
	}
	return out.String()
}

func TestTerminalRevision_DeclaredInputIsOneLastFlagWithTerminalHead(t *testing.T) {
	e := newTREnv(t, lockWithInputs(terminalRevisionInput))
	leaf := filepath.Join(e.root, "leaf")
	e.head(leaf, trSHA, nil)
	out := e.dryRun(t, BuildOptions{})
	want := "--override-input " + terminalRevisionInput + " " + pureRef(leaf, trSHA)
	if !strings.HasSuffix(strings.TrimSpace(out), want) {
		t.Errorf("want the line to end with %q:\n%s", want, out)
	}
	if n := strings.Count(out, terminalRevisionInput); n != 1 {
		t.Errorf("flag emitted %d times, want 1:\n%s", n, out)
	}
}

func TestTerminalRevision_NotDeclaredLeavesArgvUnchanged(t *testing.T) {
	for name, lock := range map[string]string{
		"no lock":        "",
		"other inputs":   lockWithInputs("nixpkgs"),
		"unrelated name": lockWithInputs("pn-terminal-revision-x"),
	} {
		t.Run(name, func(t *testing.T) {
			e := newTREnv(t, lock)
			out := e.dryRun(t, BuildOptions{})
			if strings.Contains(out, "override-input") || strings.Contains(out, terminalRevisionInput) {
				t.Errorf("argv must be unchanged:\n%s", out)
			}
			if len(e.fake.Calls()) != 0 {
				t.Errorf("git must not be consulted when the input is absent: %v", e.fake.Calls())
			}
		})
	}
}

func TestTerminalRevision_OverridePathTerminalUsesThatDirectoryAndItsHead(t *testing.T) {
	e := newTREnv(t, lockWithInputs(terminalRevisionInput))
	// The worktree/workforest member that stands in for the terminal.
	member := mkRepoDir(t, t.TempDir(), "leaf")
	writeFile(t, filepath.Join(member, "flake.lock"), lockWithInputs(terminalRevisionInput))
	e.head(member, trSHA, nil)
	out := e.dryRun(t, BuildOptions{OverridePaths: map[string]string{"leaf": member}})
	want := "--override-input " + terminalRevisionInput + " " + pureRef(member, trSHA)
	if !strings.Contains(out, want) {
		t.Errorf("want %q in:\n%s", want, out)
	}
	if strings.Contains(out, filepath.Join(e.root, "leaf")+"?rev=") {
		t.Errorf("canonical clone must not be pinned:\n%s", out)
	}
}

func TestTerminalRevision_GitFailureSkipsFlagWarnsAndContinues(t *testing.T) {
	e := newTREnv(t, lockWithInputs(terminalRevisionInput))
	e.head(filepath.Join(e.root, "leaf"), "", errors.New("not a git repository"))
	out := e.dryRun(t, BuildOptions{})
	if strings.Contains(out, "--override-input") {
		t.Errorf("no flag expected on git failure:\n%s", out)
	}
	if n := strings.Count(out, "warning: not pinning "+terminalRevisionInput); n != 1 {
		t.Errorf("want exactly one warning, got %d:\n%s", n, out)
	}
	if !strings.Contains(out, "darwin-rebuild build") {
		t.Errorf("the build command must still print:\n%s", out)
	}
}

func TestTerminalRevision_UnreadableLockSkipsFlagWarnsAndContinues(t *testing.T) {
	e := newTREnv(t, "{not json")
	out := e.dryRun(t, BuildOptions{})
	if strings.Contains(out, "--override-input") || !strings.Contains(out, "warning: not pinning") {
		t.Errorf("want a warning and no flag:\n%s", out)
	}
}

func TestTerminalRevision_IsNotARecordedOverride(t *testing.T) {
	// The recorded set is overriddenInputs(resolvedOverrides); the revision pin is
	// built separately and never enters it.
	e := newTREnv(t, lockWithInputs(terminalRevisionInput))
	e.head(filepath.Join(e.root, "leaf"), trSHA, nil)
	rs := e.w.resolveOverridesFor("leaf", overrideOpts{})
	if got := overriddenInputs(rs); !reflect.DeepEqual(got, map[string]string{}) && len(got) != 0 {
		t.Errorf("overriddenInputs = %v, want none", got)
	}
	for _, r := range rs {
		if r.alias == terminalRevisionInput {
			t.Errorf("resolved overrides contain %s", terminalRevisionInput)
		}
	}
}
