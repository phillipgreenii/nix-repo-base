//go:build realnix

package main

// Real-nix test of the pn-terminal-revision override `pn workspace build` adds
// when the terminal flake declares a root input of that name. Nothing is mocked:
// the fixtures are real flakes in real git repositories, driven through the real
// pn binary (its build_command is a plain `nix eval` of the terminal's terminalRev
// output, so nix receives exactly the override flags pn assembled) and the real
// nix. They SKIP where no nix daemon is reachable (global rule V-3).
//
// The premise it pins: with a sibling clone that differs from the terminal's lock,
// the sibling --override-input flags make nix drop self.rev of a clean terminal,
// and the extra pin restores the terminal's own commit.

import (
	"context"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/phillipgreenii/x/gitfixture"
)

const trTerminalFlake = `{
  description = "fixture terminal";
  inputs.sibling.url = "git+file://@@SIBLING@@";
  inputs.pn-terminal-revision = { url = "path:./pn-terminal-revision"; flake = false; };
  outputs = { self, sibling, pn-terminal-revision }: {
    terminalRev = self.rev or self.dirtyRev or pn-terminal-revision.rev or "unknown";
  };
}
`

const trSiblingFlake = `{
  description = "fixture sibling";
  outputs = _: { v = "@@V@@"; };
}
`

type trFixture struct {
	e                 *nbEnv
	terminal, sibling *gitfixture.Repo
	head              string
}

func newTRFixture(t *testing.T) *trFixture {
	t.Helper()
	ctx := context.Background()
	e := newNBEnv(t)
	sibling, err := gitfixture.NewRepo(ctx, e.root, gitfixture.RepoOptions{Suite: t.Name(), Name: "sibling"})
	if err != nil {
		t.Fatal(err)
	}
	terminal, err := sibling.NewSibling(ctx, "terminal", gitfixture.RepoOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := sibling.Commit(ctx, "sibling: one", map[string]string{"flake.nix": strings.Replace(trSiblingFlake, "@@V@@", "1", 1)}); err != nil {
		t.Fatal(err)
	}
	files := map[string]string{
		"flake.nix":                     strings.Replace(trTerminalFlake, "@@SIBLING@@", sibling.Dir, 1),
		"pn-terminal-revision/stub.txt": "stub\n",
	}
	if _, err := terminal.Commit(ctx, "terminal: flake", files); err != nil {
		t.Fatal(err)
	}
	if _, se, code := runIn(t, terminal.Dir, e.env, "nix", "flake", "lock"); code != 0 {
		t.Fatalf("nix flake lock: exit %d: %s", code, se)
	}
	lock, err := os.ReadFile(filepath.Join(terminal.Dir, "flake.lock"))
	if err != nil {
		t.Fatal(err)
	}
	_, err = terminal.Commit(ctx, "terminal: lock", map[string]string{"flake.lock": string(lock)})
	if err != nil {
		t.Fatal(err)
	}
	// The sibling clone moves on, so it differs from the terminal's lock.
	if _, err := sibling.Commit(ctx, "sibling: two", map[string]string{"flake.nix": strings.Replace(trSiblingFlake, "@@V@@", "2", 1)}); err != nil {
		t.Fatal(err)
	}
	headSHA, err := terminal.Client.Run(ctx, "rev-parse", "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	toml := "[workspace]\nid = \"terminal-revision-fixture\"\nterminal = \"terminal\"\n" +
		"build_command = \"nix eval --no-write-lock-file --raw {terminal_nix_dir}#terminalRev\"\n" +
		"\n[repos.sibling]\nurl = \"git+file://" + sibling.Dir + "\"\n" +
		"\n[repos.terminal]\nurl = \"git+file://" + terminal.Dir + "\"\n"
	if err := os.WriteFile(filepath.Join(e.root, "pn-workspace.toml"), []byte(toml), 0o644); err != nil {
		t.Fatal(err)
	}
	disableDiskGuard(t, e)
	if _, se, code := e.pn(t, e.root, "allow"); code != 0 {
		t.Fatalf("pn workspace allow: exit %d: %s", code, se)
	}
	return &trFixture{e: e, terminal: terminal, sibling: sibling, head: strings.TrimSpace(string(headSHA))}
}

var trRevLine = regexp.MustCompile(`([0-9a-f]{40}(?:-dirty)?|unknown)Build successful`)

// pnRev runs `pn workspace build` and returns the revision the terminal's terminalRev
// output evaluated to under pn's assembled override flags.
func (f *trFixture) pnRev(t *testing.T) string {
	t.Helper()
	out, se, code := f.e.pn(t, f.e.root, "build")
	if code != 0 {
		t.Fatalf("pn workspace build: exit %d\nstdout:\n%s\nstderr:\n%s", code, out, se)
	}
	// nix eval --raw prints no newline, so pn's trailer follows the value directly.
	sm := trRevLine.FindStringSubmatch(out)
	if sm == nil {
		t.Fatalf("no revision line in build output:\n%s", out)
	}
	return sm[1]
}

func TestTerminalRevision_RealNix_PnsOverridesKeepTheTerminalsOwnCommit(t *testing.T) {
	f := newTRFixture(t)

	// Negative control: the sibling override alone (what pn passed before) loses self.rev.
	out, se, code := runIn(t, f.terminal.Dir, f.e.env, "nix", "eval", "--no-write-lock-file", "--raw",
		"--override-input", "sibling", "git+file://"+f.sibling.Dir, ".#terminalRev")
	if code != 0 {
		t.Fatalf("control eval: exit %d: %s", code, se)
	}
	if out != "unknown" {
		t.Skipf("this nix keeps self.rev under a sibling override (%q): the premise no longer holds", out)
	}

	// With pn's flags (sibling override plus the terminal-revision pin) it is HEAD.
	if got := f.pnRev(t); got != f.head {
		t.Errorf("pn build evaluated rev %q, want the terminal's HEAD %q", got, f.head)
	}

	// A tracked uncommitted change ends in -dirty.
	if err := os.WriteFile(filepath.Join(f.terminal.Dir, "pn-terminal-revision", "stub.txt"), []byte("changed\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := f.pnRev(t); got != f.head+"-dirty" {
		t.Errorf("dirty terminal evaluated rev %q, want %q", got, f.head+"-dirty")
	}
}

// disableDiskGuard turns the rebuild disk guard off for the fixture: it would
// refuse a build on a host with little free store space, which says nothing
// about this test. A value that weakens the guard is honoured only from a file
// under /nix/store, so the config is added to the store and symlinked in.
func disableDiskGuard(t *testing.T, e *nbEnv) {
	t.Helper()
	src := filepath.Join(e.scratch, "rebuild.toml.src")
	if err := os.WriteFile(src, []byte("[disk_guard]\nmode = \"off\"\n# "+e.uniq+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stored, se, code := runIn(t, e.scratch, e.env, "nix", "store", "add", "--mode", "flat", "--name", "rebuild.toml", src)
	if code != 0 {
		t.Skipf("cannot add the disk-guard config to the store (exit %d): %s", code, se)
	}
	dir := filepath.Join(e.scratch, "xdg-config", "pn")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(strings.TrimSpace(stored), filepath.Join(dir, "rebuild.toml")); err != nil {
		t.Fatal(err)
	}
}
