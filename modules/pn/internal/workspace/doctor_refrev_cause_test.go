// internal/workspace/doctor_refrev_cause_test.go
package workspace

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
)

const lsRemoteURL = "https://u:tok3n@example.com/o/r.git"

// branchSyncedFor runs resolveRefRevs + checkBranches for one repo whose
// ls-remote is scripted on a FakeRunner (no real network contact).
func branchSyncedFor(t *testing.T, res exec.Result, err error, offline bool) []Finding {
	t.Helper()
	root := t.TempDir()
	initRealRepo(t, filepath.Join(root, "dep"))
	fr := exec.NewFakeRunner()
	fr.AddResponse("git", []string{"ls-remote", lsRemoteURL, "refs/heads/main"}, res, err)
	ws := &Workspace{
		root: root, runner: fr,
		config: &WorkspaceConfig{Repos: map[string]RepoConfig{"dep": {URL: lsRemoteURL, Branch: "main"}}},
	}
	refRev, skipped, skipMsg := ws.resolveRefRevs(context.Background(), "primary", offline)
	env := &doctorEnv{ws: ws, mode: "primary", offline: offline, refRev: refRev, skipped: skipped, skipMsg: skipMsg}
	return ws.checkBranches(context.Background(), env)
}

func synced(t *testing.T, fs []Finding) Finding {
	t.Helper()
	for _, f := range fs {
		if f.CheckID == "branch-synced" {
			return f
		}
	}
	t.Fatalf("no branch-synced finding in %+v", fs)
	return Finding{}
}

func gitFail(stderr string) (exec.Result, error) {
	r := exec.Result{ExitCode: 128, Stderr: []byte(stderr)}
	return r, &exec.CommandError{Name: "git", Result: r}
}

func TestBranchSynced_GitFailureShowsCauseAndStaysSkipped(t *testing.T) {
	t.Parallel()
	res, err := gitFail("\nfatal: unable to access 'https://u:tok3n@example.com/o/r.git/': Could not resolve host: example.com\nhint: more\n")
	f := synced(t, branchSyncedFor(t, res, err, false))
	if !f.Skipped {
		t.Fatal("finding must stay Skipped")
	}
	if !strings.Contains(f.Message, "Could not resolve host: example.com") {
		t.Errorf("cause missing: %q", f.Message)
	}
	if strings.Contains(f.Message, "tok3n") || strings.Contains(f.Message, "u:") {
		t.Errorf("credentials leaked: %q", f.Message)
	}
	if strings.Contains(f.Message, "hint: more") {
		t.Errorf("only the first line may be shown: %q", f.Message)
	}
	rep := &DoctorReport{Findings: []Finding{f}}
	if rep.ExitCode(true) != 0 {
		t.Error("--strict must still exit 0 for a Skipped finding")
	}
}

func TestBranchSynced_BranchMissingKeepsNoUpstreamWording(t *testing.T) {
	t.Parallel()
	f := synced(t, branchSyncedFor(t, exec.Result{}, nil, false))
	if !f.Skipped || f.Message != "remote rev unresolved (no upstream?)" {
		t.Fatalf("got %+v", f)
	}
}

func TestBranchSynced_OfflineMessageUnchanged(t *testing.T) {
	t.Parallel()
	f := synced(t, branchSyncedFor(t, exec.Result{}, nil, true))
	if !f.Skipped || f.Message != "remote comparison skipped" {
		t.Fatalf("got %+v", f)
	}
}

func TestCauseLine_TruncatesLongLine(t *testing.T) {
	t.Parallel()
	got := causeLine(strings.Repeat("x", 1000), "")
	if len([]rune(got)) > maxCauseLen+3 {
		t.Errorf("not truncated: %d runes", len([]rune(got)))
	}
}

func TestCauseLine_FallbackAndRedaction(t *testing.T) {
	t.Parallel()
	if got := causeLine("  \n", "exec: not found"); got != "exec: not found" {
		t.Errorf("fallback: %q", got)
	}
	got := causeLine("fatal: ssh://git:pw@h.example/x and https://a@h/y failed", "")
	if strings.Contains(got, "pw") || strings.Contains(got, "a@") {
		t.Errorf("credentials leaked: %q", got)
	}
}

func extraRemoteFinding(t *testing.T, url string, res exec.Result, err error) *Finding {
	t.Helper()
	fr := exec.NewFakeRunner()
	fr.AddResponse("git", []string{"ls-remote", url, "refs/heads/main"}, res, err)
	ws := &Workspace{root: t.TempDir(), runner: fr, config: &WorkspaceConfig{}}
	return ws.extraRemoteSyncedFinding(context.Background(), "apps", "/d", "mirror", url, "main", "aaaaaaa")
}

func TestExtraRemote_GitFailureShowsCauseWithoutCredentials(t *testing.T) {
	t.Parallel()
	res, err := gitFail("fatal: Authentication failed for 'https://u:tok3n@example.com/o/r.git/'\n")
	f := extraRemoteFinding(t, lsRemoteURL, res, err)
	if f == nil || !f.Skipped {
		t.Fatalf("want Skipped finding, got %+v", f)
	}
	if !strings.Contains(f.Message, "git ls-remote failed: fatal: Authentication failed") {
		t.Errorf("cause missing: %q", f.Message)
	}
	if strings.Contains(f.Message, "tok3n") {
		t.Errorf("credentials leaked: %q", f.Message)
	}
}

func TestExtraRemote_BranchMissingSaysSo(t *testing.T) {
	t.Parallel()
	f := extraRemoteFinding(t, lsRemoteURL, exec.Result{}, nil)
	if f == nil || !strings.Contains(f.Message, "returned no refs/heads/main") || strings.Contains(f.Message, "failed") {
		t.Fatalf("got %+v", f)
	}
	if strings.Contains(f.Message, "tok3n") {
		t.Errorf("credentials leaked: %q", f.Message)
	}
}

func TestExtraRemote_BehindMessageRedactsURL(t *testing.T) {
	t.Parallel()
	f := extraRemoteFinding(t, lsRemoteURL, exec.Result{Stdout: []byte("bbbbbbbbbbbb\trefs/heads/main\n")}, nil)
	if f == nil || strings.Contains(f.Message, "tok3n") {
		t.Fatalf("got %+v", f)
	}
}
