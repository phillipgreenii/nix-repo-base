package workspace

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/eventlog"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry/telemetrytest"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetrycfg"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/trust"
)

func mustMkdir(t *testing.T, d string) {
	t.Helper()
	if err := os.MkdirAll(d, 0o755); err != nil {
		t.Fatal(err)
	}
}

// trustWS records trust for root under an isolated XDG_STATE_HOME so hook-firing
// tests pass the RunEventHooks trust gate (bead pg2-oymai).
func trustWS(t *testing.T, root string) {
	t.Helper()
	t.Setenv("XDG_STATE_HOME", t.TempDir())
	if err := trust.Allow(root); err != nil {
		t.Fatalf("trust.Allow(%s): %v", root, err)
	}
}

// TestNixHookVars_InjectsConsumerOverrides verifies that a {nix_run} expansion
// for a consumer repo carries that repo's --override-input flags (from the lock)
// and an absolute flakeref, single-quoted — exercising the production path
// (nixHookVarsForLock + expandNixRunTokens) RunEventHooks uses.
func TestNixHookVars_InjectsConsumerOverrides(t *testing.T) {
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), "[repos.repo-base]\nurl=\"github:o/repo-base\"\n[repos.consumer]\nurl=\"github:o/consumer\"\n")
	for _, r := range []string{"repo-base", "consumer"} {
		mustMkdir(t, filepath.Join(root, r))
		writeFile(t, filepath.Join(root, r, "flake.nix"), "{}")
	}
	// A lock matching the config exactly ⇒ effectiveLock returns it without
	// deriving (no nix eval in unit tests).
	lk := &Lock{
		Repos: map[string]LockRepoEntry{
			"repo-base": {FlakePath: "flake.nix", RemoteURL: "github:o/repo-base"},
			"consumer":  {FlakePath: "flake.nix", RemoteURL: "github:o/consumer"},
		},
		Edges: []LockEdge{{Consumer: "consumer", Alias: "base", Target: "repo-base"}},
	}
	if err := WriteLock(filepath.Join(root, LockFileName), lk); err != nil {
		t.Fatal(err)
	}

	w, err := Open(root, exec.NewFakeRunner())
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	vars := w.nixHookVarsForLock("consumer", lk)
	got, _, err := expandNixRunTokens("{nix_run install-pre-commit-hooks}", vars)
	if err != nil {
		t.Fatalf("expandNixRunTokens: %v", err)
	}
	wantOverride := "--override-input base 'git+file://" + filepath.Join(root, "repo-base") + "'"
	if !strings.Contains(got, wantOverride) {
		t.Errorf("missing override in %q", got)
	}
	if !strings.HasSuffix(got, "'"+filepath.Join(root, "consumer")+"#install-pre-commit-hooks'") {
		t.Errorf("bad flakeref suffix in %q", got)
	}
}

// TestRunEventHooks_RepoScopedFiresForProcessedRepoOnly verifies a repo-scoped
// hook fires only for the repo that declares it (a), runs in that repo's dir,
// and is skipped for a repo (b) that has no matching hook.
func TestRunEventHooks_RepoScopedFiresForProcessedRepoOnly(t *testing.T) {
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), "[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"{nix_run install-pre-commit-hooks}\"]\n[repos.b]\nurl=\"github:o/b\"\n")
	for _, r := range []string{"a", "b"} {
		mustMkdir(t, filepath.Join(root, r))
		writeFile(t, filepath.Join(root, r, "flake.nix"), "{}")
	}
	lk := &Lock{Repos: map[string]LockRepoEntry{
		"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"},
		"b": {FlakePath: "flake.nix", RemoteURL: "github:o/b"},
	}}
	if err := WriteLock(filepath.Join(root, LockFileName), lk); err != nil {
		t.Fatal(err)
	}
	wantCmd := "nix run '" + filepath.Join(root, "a") + "#install-pre-commit-hooks'"
	f := exec.NewFakeRunner()
	f.AddResponse("sh", []string{"-c", wantCmd}, exec.Result{}, nil)

	w, err := Open(root, f)
	if err != nil {
		t.Fatal(err)
	}
	trustWS(t, root)
	// processed = both repos; only "a" declares the post-rebase hook.
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a", "b"}, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	var sh []exec.Call
	for _, c := range f.Calls() {
		if c.Name == "sh" {
			sh = append(sh, c)
		}
	}
	if len(sh) != 1 {
		t.Fatalf("want 1 sh call (repo a only), got %d", len(sh))
	}
	if sh[0].Opts.Dir != filepath.Join(root, "a") {
		t.Errorf("cwd = %q, want repo a", sh[0].Opts.Dir)
	}
	if !sh[0].Opts.PropagateTrace {
		t.Error("per-repo hook must set PropagateTrace (pg2-u2pnh)")
	}
}

// TestRunEventHooks_InstallRunsInFlakeSubdirectory verifies the installer hook
// runs with its working directory in the repo's flake directory (a repo whose
// flake is <repo>/nix/flake.nix), because the installer records the reinstall
// command's directory from its cwd; any other {nix_run} hook keeps the repo root.
func TestRunEventHooks_InstallRunsInFlakeSubdirectory(t *testing.T) {
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), "[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"{nix_run install-pre-commit-hooks}\", \"{nix_run other-attr}\"]\n")
	mustMkdir(t, filepath.Join(root, "a", "nix"))
	writeFile(t, filepath.Join(root, "a", "nix", "flake.nix"), "{}")
	lk := &Lock{Repos: map[string]LockRepoEntry{
		"a": {FlakePath: "nix/flake.nix", RemoteURL: "github:o/a"},
	}}
	if err := WriteLock(filepath.Join(root, LockFileName), lk); err != nil {
		t.Fatal(err)
	}
	f := exec.NewFakeRunner()
	f.AddResponse("sh", []string{"-c", "nix run '" + filepath.Join(root, "a", "nix") + "#install-pre-commit-hooks'"}, exec.Result{}, nil)
	f.AddResponse("sh", []string{"-c", "nix run '" + filepath.Join(root, "a", "nix") + "#other-attr'"}, exec.Result{}, nil)

	w, err := Open(root, f)
	if err != nil {
		t.Fatal(err)
	}
	trustWS(t, root)
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a"}, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	var sh []exec.Call
	for _, c := range f.Calls() {
		if c.Name == "sh" {
			sh = append(sh, c)
		}
	}
	if len(sh) != 2 {
		t.Fatalf("want 2 sh calls, got %d", len(sh))
	}
	if want := filepath.Join(root, "a", "nix"); sh[0].Opts.Dir != want {
		t.Errorf("installer cwd = %q, want flake dir %q", sh[0].Opts.Dir, want)
	}
	if want := filepath.Join(root, "a"); sh[1].Opts.Dir != want {
		t.Errorf("other hook cwd = %q, want repo root %q", sh[1].Opts.Dir, want)
	}
}

// openHookWS writes a minimal workspace with the given toml body + a flake.nix in
// each named repo, optionally writes a matching lock, and opens it on runner f.
func openHookWS(t *testing.T, tomlBody string, repos []string, lk *Lock) *Workspace {
	t.Helper()
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), tomlBody)
	for _, r := range repos {
		mustMkdir(t, filepath.Join(root, r))
		writeFile(t, filepath.Join(root, r, "flake.nix"), "{}")
	}
	if lk != nil {
		if err := WriteLock(filepath.Join(root, LockFileName), lk); err != nil {
			t.Fatal(err)
		}
	}
	w, err := Open(root, exec.NewFakeRunner())
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	// openHookWS is used only by hook-firing tests; trust the root so the
	// RunEventHooks trust gate (bead pg2-oymai) does not block them.
	trustWS(t, root)
	return w
}

// TestRunEventHooks_RoutesStdoutStderrToSeparateWriters verifies the per-repo
// hook subprocess is wired with Stdout=out and Stderr=errOut (not merged onto a
// single writer) — the writer-discipline fix (bd pg2-4g2h).
func TestRunEventHooks_RoutesStdoutStderrToSeparateWriters(t *testing.T) {
	lk := &Lock{Repos: map[string]LockRepoEntry{"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"}}}
	w := openHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"echo hi\"]\n",
		[]string{"a"}, lk)
	f := w.runner.(*exec.FakeRunner)
	f.AddResponse("sh", []string{"-c", "echo hi"}, exec.Result{}, nil)

	var out, errOut bytes.Buffer
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a"}, &out, &errOut); err != nil {
		t.Fatal(err)
	}
	var sh *exec.Call
	for i := range f.Calls() {
		if f.Calls()[i].Name == "sh" {
			c := f.Calls()[i]
			sh = &c
		}
	}
	if sh == nil {
		t.Fatal("no sh call recorded")
	}
	if sh.Opts.Stdout != io.Writer(&out) {
		t.Errorf("subprocess Stdout not wired to out")
	}
	if sh.Opts.Stderr != io.Writer(&errOut) {
		t.Errorf("subprocess Stderr not wired to errOut (want separate from out)")
	}
}

// TestRunEventHooks_PostHookFailureWarnsToErrOut verifies a failing post-hook
// warns to errOut (not out, not os.Stderr) and does not propagate (bd pg2-4g2h).
func TestRunEventHooks_PostHookFailureWarnsToErrOut(t *testing.T) {
	lk := &Lock{Repos: map[string]LockRepoEntry{"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"}}}
	w := openHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"boom\"]\n",
		[]string{"a"}, lk)
	f := w.runner.(*exec.FakeRunner)
	f.AddResponse("sh", []string{"-c", "boom"}, exec.Result{Stderr: []byte("kaboom")}, errBoom)

	var out, errOut bytes.Buffer
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a"}, &out, &errOut); err != nil {
		t.Fatalf("post-hook failure must not propagate; got %v", err)
	}
	if !strings.Contains(errOut.String(), "post-hook") {
		t.Errorf("errOut missing post-hook warning; got %q", errOut.String())
	}
	if strings.Contains(out.String(), "post-hook") {
		t.Errorf("warning leaked to out: %q", out.String())
	}
}

// TestRunEventHooks_SkipsLockDerivationWithoutNixRunToken verifies the effective
// lock is NOT derived (and no "effective lock unavailable" warning is emitted)
// when a matched hook has no {nix_run} token — the laziness fix that avoids
// O(N^2) nix evals and spurious warnings on token-free hooks (bd pg2-4g2h).
func TestRunEventHooks_SkipsLockDerivationWithoutNixRunToken(t *testing.T) {
	// No lock on disk ⇒ eager code would derive (nix eval) and warn; lazy must not.
	w := openHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"echo hi\"]\n",
		[]string{"a"}, nil)
	f := w.runner.(*exec.FakeRunner)
	f.AddResponse("sh", []string{"-c", "echo hi"}, exec.Result{}, nil)

	var out, errOut bytes.Buffer
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a"}, &out, &errOut); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(errOut.String(), "effective lock unavailable") {
		t.Errorf("token-free hook should not derive/warn about the lock; got %q", errOut.String())
	}
}

// TestRunEventHooks_PerRepoPreHookFailureAborts covers the load-bearing
// pre-hook abort branch: a failing per-repo pre-* hook must abort the command
// (return the error), not warn-and-continue (bd pg2-eo09).
func TestRunEventHooks_PerRepoPreHookFailureAborts(t *testing.T) {
	lk := &Lock{Repos: map[string]LockRepoEntry{"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"}}}
	w := openHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"pre-rebase\"]\nrun=[\"gate\"]\n",
		[]string{"a"}, lk)
	f := w.runner.(*exec.FakeRunner)
	f.AddResponse("sh", []string{"-c", "gate"}, exec.Result{Stderr: []byte("nope")}, errBoom)

	var out, errOut bytes.Buffer
	err := w.RunEventHooks(context.Background(), HookPhasePre, "rebase", []string{"a"}, &out, &errOut)
	if err == nil {
		t.Fatal("a failing per-repo pre-hook must abort (return error), not continue")
	}
	if !strings.Contains(err.Error(), "pre-hook") || !strings.Contains(err.Error(), "a") {
		t.Errorf("error should name the failing pre-hook and its repo; got %v", err)
	}
}

// TestProcessedReposFor covers the per-command repo-set mapping (bd pg2-eo09):
// repo-iterating commands and upgrade process every repo; build/apply process
// only the terminal; everything else processes none.
func TestProcessedReposFor(t *testing.T) {
	lk := &Lock{Repos: map[string]LockRepoEntry{
		"term": {FlakePath: "flake.nix", RemoteURL: "github:o/term"},
		"base": {FlakePath: "flake.nix", RemoteURL: "github:o/base"},
	}}
	w := openHookWS(t,
		"[workspace]\nterminal=\"term\"\n[repos.term]\nurl=\"github:o/term\"\n[repos.base]\nurl=\"github:o/base\"\n",
		[]string{"term", "base"}, lk)
	ctx := context.Background()
	all := []string{"base", "term"}
	cases := []struct {
		cmd  string
		want []string
	}{
		{"clone", all},
		{"rebase", all},
		{"update", all},
		{"status", all},
		{"flake-check", all},
		{"format", all},
		{"push", all},
		{"pre-commit-check", all},
		{"upgrade", all},
		{"build", []string{"term"}},
		{"apply", []string{"term"}},
		{"lock", nil},
		{"tree", nil},
		{"init", nil},
	}
	for _, tc := range cases {
		got := w.ProcessedReposFor(ctx, tc.cmd)
		sorted := append([]string(nil), got...)
		sort.Strings(sorted)
		if !slices.Equal(sorted, tc.want) {
			t.Errorf("processedReposFor(%q) = %v; want %v", tc.cmd, sorted, tc.want)
		}
	}
}

// TestRunEventHooks_EnforcedGateRunsOnUpgrade proves the enforced gate actually
// fires during `pn workspace upgrade`: after EnforceKeys, the gate [[hooks]]
// entry carries post-upgrade, so RunEventHooks(post,"upgrade") triggers it —
// closing the gap where upgrade bypassed the post-apply gate (bd pg2-vn2k).
func TestRunEventHooks_EnforcedGateRunsOnUpgrade(t *testing.T) {
	root := t.TempDir()
	p := filepath.Join(root, "pn-workspace.toml")
	writeFile(t, p, "[workspace]\nid = 'x'\n[repos.a]\nurl = \"github:o/a\"\n")
	if _, err := EnforceKeys(p, "x", "pb gate check", "", ""); err != nil {
		t.Fatalf("EnforceKeys: %v", err)
	}
	f := exec.NewFakeRunner()
	f.AddResponse("sh", []string{"-c", "pb gate check"}, exec.Result{}, nil)
	w, err := Open(root, f)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	trustWS(t, root)
	// processed=nil: the workspace-scoped gate fires independent of repo set.
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "upgrade", nil, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	ran := false
	for _, c := range f.Calls() {
		if c.Name == "sh" && len(c.Args) == 2 && c.Args[1] == "pb gate check" {
			ran = true
		}
	}
	if !ran {
		t.Error("enforced gate 'pb gate check' did NOT run on post-upgrade")
	}
}

// untrustedHookWS opens a hook-declaring workspace WITHOUT establishing trust
// (isolated empty XDG_STATE_HOME), for exercising the RunEventHooks trust gate.
func untrustedHookWS(t *testing.T, tomlBody string, repos []string) *Workspace {
	t.Helper()
	t.Setenv("XDG_STATE_HOME", t.TempDir())
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), tomlBody)
	for _, r := range repos {
		mustMkdir(t, filepath.Join(root, r))
		writeFile(t, filepath.Join(root, r, "flake.nix"), "{}")
	}
	w, err := Open(root, exec.NewFakeRunner())
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	return w
}

// TestRunEventHooks_UntrustedPreAborts: an untrusted workspace with a matching
// pre-hook aborts with ErrUntrusted and executes NO `sh` (bead pg2-oymai).
func TestRunEventHooks_UntrustedPreAborts(t *testing.T) {
	w := untrustedHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"pre-rebase\"]\nrun=[\"gate\"]\n",
		[]string{"a"})
	f := w.runner.(*exec.FakeRunner)
	var out, errOut bytes.Buffer
	err := w.RunEventHooks(context.Background(), HookPhasePre, "rebase", []string{"a"}, &out, &errOut)
	if !errors.Is(err, trust.ErrUntrusted) {
		t.Fatalf("untrusted pre-hook must abort with ErrUntrusted; got %v", err)
	}
	if n := len(shCalls(f)); n != 0 {
		t.Errorf("no hook may run when untrusted; got %d sh calls", n)
	}
}

// TestRunEventHooks_UntrustedPostWarnsAndSkips: an untrusted workspace with a
// matching post-hook warns and skips (no error, no `sh`) (bead pg2-oymai).
func TestRunEventHooks_UntrustedPostWarnsAndSkips(t *testing.T) {
	w := untrustedHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"echo hi\"]\n",
		[]string{"a"})
	f := w.runner.(*exec.FakeRunner)
	var out, errOut bytes.Buffer
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a"}, &out, &errOut); err != nil {
		t.Fatalf("untrusted post-hook must not error; got %v", err)
	}
	if n := len(shCalls(f)); n != 0 {
		t.Errorf("untrusted post-hook must be skipped; got %d sh calls", n)
	}
	if !strings.Contains(errOut.String(), "not trusted") {
		t.Errorf("expected untrusted warning on errOut; got %q", errOut.String())
	}
}

// TestRunEventHooks_NonMatchingEventNeedsNoTrust: even untrusted, an event with
// no matching hook incurs no trust check, no fire, no error (bead pg2-oymai).
func TestRunEventHooks_NonMatchingEventNeedsNoTrust(t *testing.T) {
	w := untrustedHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"echo hi\"]\n",
		[]string{"a"})
	f := w.runner.(*exec.FakeRunner)
	var out, errOut bytes.Buffer
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "status", []string{"a"}, &out, &errOut); err != nil {
		t.Fatalf("non-matching event must not error even untrusted; got %v", err)
	}
	if n := len(shCalls(f)); n != 0 {
		t.Errorf("non-matching event must not fire; got %d sh calls", n)
	}
	if errOut.Len() != 0 {
		t.Errorf("non-matching event must not warn; got %q", errOut.String())
	}
}

var errBoom = errors.New("boom")

// bundleHookWS is openHookWS for a single repo "a" that declares the
// install-pre-commit-hooks hook and is a real git repo with a tracked
// flake.lock/flake.nix, so a fake hook bundle can be laid down in it.
func bundleHookWS(t *testing.T, attr string) (*Workspace, string) {
	t.Helper()
	lk := &Lock{Repos: map[string]LockRepoEntry{"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"}}}
	w := openHookWS(t,
		"[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-clone\"]\nrun=[\"{nix_run "+attr+"}\"]\n",
		[]string{"a"}, lk)
	repoDir := filepath.Join(w.root, "a")
	initRealRepo(t, repoDir)
	writeFile(t, filepath.Join(repoDir, "flake.lock"), "{}\n")
	runGitT(t, repoDir, "add", "flake.lock", "flake.nix")
	runGitT(t, repoDir, "commit", "-q", "-m", "flake")
	return w, repoDir
}

// TestInstallHookUpToDate covers the idempotency-gate predicate directly (bead
// pg2-19rcj, rekeyed by pg2-pla9d.10): true only for a present bundle (in a
// linked worktree, the worktree's OWN private one). Everything else, including
// a clone that holds only an old .pre-commit-config.yaml symlink (R4: reads
// missing), must run the installer.
func TestInstallHookUpToDate(t *testing.T) {
	t.Parallel()
	t.Run("not a git work tree", func(t *testing.T) {
		if installHookUpToDate(t.Context(), t.TempDir()) {
			t.Error("a non-repo directory must run the installer")
		}
	})
	// Repos are shared across the subtests that can safely share one (each
	// repo costs a template copy plus the git calls of writeFakeBundle). The
	// subtests run sequentially and leave their repo as they found it.
	noBundle := hbRepo(t) // never gets a bundle
	t.Run("no bundle", func(t *testing.T) {
		if installHookUpToDate(t.Context(), noBundle) {
			t.Error("a clone with no bundle must run the installer")
		}
	})
	t.Run("old config symlink only", func(t *testing.T) {
		link := filepath.Join(noBundle, ".pre-commit-config.yaml")
		if err := os.Symlink("/nix/store/deadbeefdeadbeefdeadbeefdeadbeef-gone/config.yaml", link); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Remove(link) })
		if installHookUpToDate(t.Context(), noBundle) {
			t.Error("an old config symlink is not a bundle: the installer must run")
		}
	})
	withBundle := hbRepo(t)
	writeFakeBundle(t, withBundle, hbBundleOpts{})
	t.Run("present bundle", func(t *testing.T) {
		if !installHookUpToDate(t.Context(), withBundle) {
			t.Error("a present bundle must skip the installer")
		}
	})
	t.Run("stale bundle", func(t *testing.T) {
		dir := hbRepo(t)
		writeFakeBundle(t, dir, hbBundleOpts{Stamp: "not-the-current-stamp"})
		if installHookUpToDate(t.Context(), dir) {
			t.Error("a stale bundle must run the installer")
		}
	})
	t.Run("linked worktree with only the shared bundle", func(t *testing.T) {
		wt := filepath.Join(filepath.Dir(withBundle), "wt")
		runGitT(t, withBundle, "worktree", "add", "-q", "-b", "feat", wt)
		if installHookUpToDate(t.Context(), wt) {
			t.Error("a linked worktree needs its OWN private bundle: the installer must run")
		}
		writeFakeBundle(t, wt, hbBundleOpts{Private: true})
		if !installHookUpToDate(t.Context(), wt) {
			t.Error("a linked worktree with a present private bundle must skip the installer")
		}
	})
}

// TestRunEventHooks_OtherNixRunAttrsUnaffectedByGate proves the gate is scoped
// to the install-pre-commit-hooks attr only: a {nix_run} hook for a DIFFERENT
// attr still fires even when the hook bundle is present.
func TestRunEventHooks_OtherNixRunAttrsUnaffectedByGate(t *testing.T) {
	w, repoDir := bundleHookWS(t, "some-other-tool")
	writeFakeBundle(t, repoDir, hbBundleOpts{})
	f := w.runner.(*exec.FakeRunner)
	f.AddResponse("sh", []string{"-c", "nix run '" + repoDir + "#some-other-tool'"}, exec.Result{}, nil)

	var out, errOut bytes.Buffer
	if err := w.RunEventHooks(context.Background(), HookPhasePost, "clone", []string{"a"}, &out, &errOut); err != nil {
		t.Fatalf("RunEventHooks: %v", err)
	}
	if n := len(shCalls(f)); n != 1 {
		t.Errorf("a non-install-pre-commit-hooks {nix_run} hook must still fire; want 1 sh call, got %d", n)
	}
}

// wrapperHookWS opens the one-repo workspace the wrapper tests use: repo "a"
// with a post-rebase {nix_run install-pre-commit-hooks} hook.
func wrapperHookWS(t *testing.T) (*Workspace, *exec.FakeRunner, string) {
	t.Helper()
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), "[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"{nix_run install-pre-commit-hooks}\"]\n")
	mustMkdir(t, filepath.Join(root, "a"))
	writeFile(t, filepath.Join(root, "a", "flake.nix"), "{}")
	lk := &Lock{Repos: map[string]LockRepoEntry{"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"}}}
	if err := WriteLock(filepath.Join(root, LockFileName), lk); err != nil {
		t.Fatal(err)
	}
	f := exec.NewFakeRunner()
	w, err := Open(root, f)
	if err != nil {
		t.Fatal(err)
	}
	trustWS(t, root)
	return w, f, root
}

// shCommandOf runs the post-rebase hooks under ctx and returns the single
// `sh -c` command string the hook produced.
func shCommandOf(t *testing.T, ctx context.Context, w *Workspace, f *exec.FakeRunner) string {
	t.Helper()
	if err := w.RunEventHooks(ctx, HookPhasePost, "rebase", []string{"a"}, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	var cmds []string
	for _, c := range f.Calls() {
		if c.Name == "sh" {
			cmds = append(cmds, c.Args[1])
		}
	}
	if len(cmds) != 1 {
		t.Fatalf("want 1 sh call, got %d", len(cmds))
	}
	return cmds[0]
}

// With telemetry on and a usable wrapper, the {nix_run} expansion runs nix
// under pg-nix-log-wrapped (TRACEPARENT comes from the hook's environment).
func TestRunEventHooks_NixRunUsesWrapperWhenTelemetryOn(t *testing.T) {
	wrapper := filepath.Join(t.TempDir(), "pg-nix-log-wrapped")
	writeFile(t, wrapper, "#!/bin/sh\n")
	if err := os.Chmod(wrapper, 0o755); err != nil {
		t.Fatal(err)
	}
	w, f, root := wrapperHookWS(t)
	tel, _ := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx = telemetrycfg.WithRunState(ctx, telemetrycfg.NewRunState(telemetrycfg.Resolution{
		Enabled: true, SpoolDir: "/state/otel-spool", Source: telemetrycfg.SourceFlag, WrapperPath: wrapper,
	}))

	got := shCommandOf(t, ctx, w, f)
	prefix := "'" + wrapper + "' '--otel-spool-dir' '/state/otel-spool' '--log-dir' '" +
		filepath.Join(os.Getenv("XDG_STATE_HOME"), "pn", "nix-logs") + "' '--' nix run "
	if !strings.HasPrefix(got, prefix) {
		t.Errorf("command = %q\nwant prefix %q", got, prefix)
	}
	if !strings.HasSuffix(got, "'"+filepath.Join(root, "a")+"#install-pre-commit-hooks'") {
		t.Errorf("flakeref lost: %q", got)
	}
}

// Telemetry off, or the wrapper absent or not executable: the expansion is the
// byte-identical bare `nix run ...`.
func TestRunEventHooks_NixRunBareWhenWrapperUnavailable(t *testing.T) {
	notExec := filepath.Join(t.TempDir(), "w")
	writeFile(t, notExec, "x")
	tel, _ := telemetrytest.New()
	on := func(wrapperPath string) context.Context {
		ctx := telemetry.WithTelemetry(context.Background(), tel)
		return telemetrycfg.WithRunState(ctx, telemetrycfg.NewRunState(telemetrycfg.Resolution{
			Enabled: true, SpoolDir: "/state/otel-spool", WrapperPath: wrapperPath,
		}))
	}
	cases := map[string]context.Context{
		"no telemetry":          context.Background(),
		"telemetry disabled":    telemetry.WithTelemetry(context.Background(), telemetry.Disabled()),
		"no wrapper path":       on(""),
		"wrapper missing":       on(filepath.Join(t.TempDir(), "absent")),
		"wrapper not exec":      on(notExec),
		"wrapper path relative": on("pg-nix-log-wrapped"),
	}
	for name, ctx := range cases {
		t.Run(name, func(t *testing.T) {
			w, f, root := wrapperHookWS(t)
			want := "nix run '" + filepath.Join(root, "a") + "#install-pre-commit-hooks'"
			if got := shCommandOf(t, ctx, w, f); got != want {
				t.Errorf("command = %q, want the unwrapped %q", got, want)
			}
		})
	}
}

// TestRunEventHooks_PostHookResultPersistedToEventLog verifies that post-phase
// hook results (command, exit code, output tail) land in events.jsonl under the
// test-controlled XDG_STATE_HOME, for both a success and a warn-only failure.
func TestRunEventHooks_PostHookResultPersistedToEventLog(t *testing.T) {
	lk := &Lock{Repos: map[string]LockRepoEntry{"a": {FlakePath: "flake.nix", RemoteURL: "github:o/a"}}}
	w := openHookWS(t,
		"[[hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"pb gate check\"]\n[repos.a]\nurl=\"github:o/a\"\n[[repos.a.hooks]]\nwhen=[\"post-rebase\"]\nrun=[\"boom\"]\n",
		[]string{"a"}, lk)
	trustWS(t, w.Root()) // sets an isolated XDG_STATE_HOME
	f := w.runner.(*exec.FakeRunner)
	f.AddResponse("sh", []string{"-c", "pb gate check"}, exec.Result{Stdout: []byte("gates ok")}, nil)
	f.AddResponse("sh", []string{"-c", "boom"}, exec.Result{ExitCode: 7, Stderr: []byte("kaboom")}, errBoom)

	if err := w.RunEventHooks(context.Background(), HookPhasePost, "rebase", []string{"a"}, &bytes.Buffer{}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(eventlog.DefaultPath())
	if err != nil {
		t.Fatalf("events.jsonl not written: %v", err)
	}
	var recs []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("bad line %q: %v", line, err)
		}
		recs = append(recs, m)
	}
	if len(recs) != 2 {
		t.Fatalf("want 2 post_hook records, got %d: %s", len(recs), data)
	}
	if r := recs[0]; r["kind"] != "post_hook" || r["command"] != "pb gate check" || r["exit_code"] != float64(0) || r["output_tail"] != "gates ok" || r["scope"] != "workspace" {
		t.Errorf("workspace record wrong: %v", r)
	}
	if r := recs[1]; r["command"] != "boom" || r["exit_code"] != float64(7) || r["level"] != "warn" || r["output_tail"] != "kaboom" || r["scope"] != "repo:a" {
		t.Errorf("repo record wrong: %v", r)
	}
}
