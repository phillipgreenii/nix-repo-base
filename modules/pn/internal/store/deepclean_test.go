package store

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
)

// ─── fixtures / helpers ────────────────────────────────────────────────────────

// deepcleanFixture creates a temp HOME and scripts the FakeRunner for a DeepClean
// run. When live is true, it scripts storeSize twice (before + after GC), the
// sudo GC call, and runtimeRootsSummary's print-roots call. When live is false
// (dry-run), it scripts the dead-paths estimate calls.
//
// It does NOT create any profile symlinks, so all processProfile sections skip
// silently (os.Lstat on /nix/var/nix/profiles/system etc. fails). Tests that
// need pruning create their own profiles and script list-generations.
func deepcleanFixture(t *testing.T, live bool) (Env, *exec.FakeRunner) {
	t.Helper()
	noSymlinkResolution(t)
	home := t.TempDir()
	f := exec.NewFakeRunner()

	if live {
		// storeSize is called twice: before sections and after GC.
		scriptStoreSize(f, "/dev/disk1", "Volume Used Space: 10.0 GB (10737418240 Bytes)")
		scriptStoreSize(f, "/dev/disk1", "Volume Used Space: 9.0 GB (9663676416 Bytes)")
		f.AddResponse("sudo", []string{"nix-store", "--gc"}, exec.Result{}, nil)
		f.AddResponse("nix", []string{"store", "optimise"}, exec.Result{}, nil)
		f.AddResponse("nix-store", []string{"--gc", "--print-roots"},
			exec.Result{Stdout: []byte("")}, nil)
	} else {
		// dead-paths estimate: sudo nix-store --gc --print-dead (empty → 0 B)
		f.AddResponse("sudo", []string{"nix-store", "--gc", "--print-dead"},
			exec.Result{Stdout: []byte("")}, nil)
	}

	// TMPDIR is a private empty dir: DeepClean walks it for nh temp roots, and an
	// unset TMPDIR would walk the real /tmp (huge on a shared host, seconds per test).
	return Env{Home: home, TMPDIR: t.TempDir()}, f
}

// writeStoreConfig writes a store.toml with the given keep_days / keep_count /
// search_dirs under env.configHome()/pn/store.toml.
func writeStoreConfig(t *testing.T, env Env, keepDays, keepCount int, searchDirs []string) {
	t.Helper()
	dir := filepath.Join(env.configHome(), "pn")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir config: %v", err)
	}
	var sb strings.Builder
	sb.WriteString("keep_days = ")
	sb.WriteString(itoa(keepDays))
	sb.WriteString("\nkeep_count = ")
	sb.WriteString(itoa(keepCount))
	sb.WriteString("\n")
	if len(searchDirs) > 0 {
		sb.WriteString("search_dirs = [")
		for i, d := range searchDirs {
			if i > 0 {
				sb.WriteString(", ")
			}
			sb.WriteString(`"`)
			sb.WriteString(d)
			sb.WriteString(`"`)
		}
		sb.WriteString("]\n")
	}
	if err := os.WriteFile(filepath.Join(dir, "store.toml"), []byte(sb.String()), 0o644); err != nil {
		t.Fatalf("write store.toml: %v", err)
	}
}

// writeStoreConfigToggles writes a store.toml with only the devbox / flox
// toggles and optional search_dirs (retention keys stay at their defaults).
func writeStoreConfigToggles(t *testing.T, env Env, devbox, flox bool, searchDirs ...string) {
	t.Helper()
	dir := filepath.Join(env.configHome(), "pn")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir config: %v", err)
	}
	body := "devbox = " + strconv.FormatBool(devbox) + "\nflox = " + strconv.FormatBool(flox) + "\n"
	if len(searchDirs) > 0 {
		quoted := make([]string, len(searchDirs))
		for i, d := range searchDirs {
			quoted[i] = strconv.Quote(d)
		}
		body += "search_dirs = [" + strings.Join(quoted, ", ") + "]\n"
	}
	if err := os.WriteFile(filepath.Join(dir, "store.toml"), []byte(body), 0o644); err != nil {
		t.Fatalf("write store.toml: %v", err)
	}
}

func itoa(n int) string {
	return strconv.Itoa(n)
}

// makeUserProfile creates a user profile symlink at
// ~/.local/state/nix/profiles/<name> and scripts its list-generations response.
// Returns the profile path.
func makeUserProfile(t *testing.T, env Env, f *exec.FakeRunner, name, genStdout string) string {
	t.Helper()
	dir := filepath.Join(env.Home, ".local/state/nix/profiles")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir profiles: %v", err)
	}
	profile := filepath.Join(dir, name)
	if err := os.Symlink("/nix/store/fake-profile", profile); err != nil {
		t.Fatalf("symlink profile: %v", err)
	}
	f.AddResponse("nix-env", []string{"--profile", profile, "--list-generations"},
		exec.Result{Stdout: []byte(genStdout)}, nil)
	return profile
}

// daysAgo returns the YYYY-MM-DD date string for n days before now.
func daysAgo(n int) string {
	return time.Now().AddDate(0, 0, -n).Format("2006-01-02")
}

// findCall returns the first recorded call matching name where every token in
// argsContain appears in the call's Args (in any position). Returns nil if none.
func findCall(calls []exec.Call, name string, argsContain ...string) *exec.Call {
	for i := range calls {
		c := calls[i]
		if c.Name != name {
			continue
		}
		all := true
		for _, want := range argsContain {
			if !slices.Contains(c.Args, want) {
				all = false
				break
			}
		}
		if all {
			return &calls[i]
		}
	}
	return nil
}

// hasDeleteGenerations reports whether any call deleted generations.
func hasDeleteGenerations(calls []exec.Call) bool {
	for _, c := range calls {
		if slices.Contains(c.Args, "--delete-generations") {
			return true
		}
	}
	return false
}

// ─── 1. TestParseKeepSince ─────────────────────────────────────────────────────

func TestParseKeepSince(t *testing.T) {
	cases := []struct {
		in       string
		wantDays int
		wantOK   bool
	}{
		{"7d", 7, true},
		{"2w", 14, true},
		{"0d", 0, true},
		{"0w", 0, true},
		{"garbage", 0, false},
		{"", 0, false},
	}
	for _, tc := range cases {
		days, ok := parseKeepSince(tc.in)
		if ok != tc.wantOK {
			t.Errorf("parseKeepSince(%q) ok = %v, want %v", tc.in, ok, tc.wantOK)
		}
		if tc.wantOK && days != tc.wantDays {
			t.Errorf("parseKeepSince(%q) days = %d, want %d", tc.in, days, tc.wantDays)
		}
	}
}

// ─── 2. TestDeepClean_InvalidKeepSince ──────────────────────────────────────────

func TestDeepClean_InvalidKeepSince(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "garbage",
	})
	if err == nil {
		t.Fatal("expected error for invalid --keep-since, got nil")
	}
	if !strings.Contains(err.Error(), "--keep-since") {
		t.Errorf("error must mention --keep-since; got: %v", err)
	}
}

// ─── 3. TestDeepClean_EmptyKeepSinceUsesConfigDefault ───────────────────────────

func TestDeepClean_EmptyKeepSinceUsesConfigDefault(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	writeStoreConfig(t, env, 14, 0, nil) // keep_days=14, keep_count=0
	// A user profile with a single generation dated 10d ago — protected by the
	// 14d config window. Empty KeepSince must NOT be treated as 0d.
	makeUserProfile(t, env, f, "fake-user",
		"   1   "+daysAgo(10)+" 12:00:00 (current)\n")

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "", Keep: -1,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	if hasDeleteGenerations(f.Calls()) {
		t.Errorf("empty KeepSince must use 14d config (gen protected); got a --delete-generations call.\n%s", buf.String())
	}
}

// ─── 4. TestDeepClean_DryRunNoDeletesNoGC ───────────────────────────────────────

func TestDeepClean_DryRunNoDeletesNoGC(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	calls := f.Calls()
	if findCall(calls, "sudo", "nix-store", "--gc") != nil && findCall(calls, "sudo", "--print-dead") == nil {
		// the only sudo nix-store --gc allowed in dry-run is the --print-dead variant
		for _, c := range calls {
			if c.Name == "sudo" && len(c.Args) == 2 && c.Args[0] == "nix-store" && c.Args[1] == "--gc" {
				t.Errorf("dry-run must not call `sudo nix-store --gc`")
			}
		}
	}
	if hasDeleteGenerations(calls) {
		t.Error("dry-run must not call --delete-generations")
	}
	if !strings.Contains(buf.String(), "DRY RUN") {
		t.Errorf("dry-run output must contain DRY RUN; got:\n%s", buf.String())
	}
}

// ─── 5. TestDeepClean_LiveRunsSudoGC ────────────────────────────────────────────

func TestDeepClean_LiveRunsSudoGC(t *testing.T) {
	env, f := deepcleanFixture(t, true)
	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: false, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	var gcCall *exec.Call
	for i := range f.Calls() {
		c := f.Calls()[i]
		if c.Name == "sudo" && len(c.Args) == 2 && c.Args[0] == "nix-store" && c.Args[1] == "--gc" {
			gcCall = &f.Calls()[i]
		}
	}
	if gcCall == nil {
		t.Fatal("live run must call `sudo nix-store --gc`")
	}
	if gcCall.Opts.Stdout == nil {
		t.Error("GC call must stream (Opts.Stdout != nil)")
	}
}

// ─── 6. TestDeepClean_RemovesResultSymlinks ─────────────────────────────────────

func TestDeepClean_RemovesResultSymlinks(t *testing.T) {
	run := func(t *testing.T, dryRun bool) (string, bool) {
		t.Helper()
		env, f := deepcleanFixture(t, !dryRun)
		searchDir := filepath.Join(env.Home, "projects")
		if err := os.MkdirAll(searchDir, 0o755); err != nil {
			t.Fatalf("mkdir searchdir: %v", err)
		}
		result := filepath.Join(searchDir, "result")
		if err := os.Symlink("/nix/store/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx-out", result); err != nil {
			t.Fatalf("symlink result: %v", err)
		}
		writeStoreConfig(t, env, 14, 3, []string{searchDir})

		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: dryRun, KeepSince: "0d", Keep: -1,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		_, lstatErr := os.Lstat(result)
		return buf.String(), lstatErr == nil // returns (output, stillExists)
	}

	t.Run("live removes", func(t *testing.T) {
		out, stillExists := run(t, false)
		if stillExists {
			t.Errorf("live run must remove result symlink; output:\n%s", out)
		}
		if !strings.Contains(out, "result symlink(s) to remove") {
			t.Errorf("output must list result symlinks; got:\n%s", out)
		}
	})
	t.Run("dry-run preserves", func(t *testing.T) {
		out, stillExists := run(t, true)
		if !stillExists {
			t.Errorf("dry-run must NOT remove result symlink; output:\n%s", out)
		}
	})
}

// ─── 7. TestDeepClean_RemovesOrphanedStandaloneHM ───────────────────────────────

func setupOrphanedHM(t *testing.T, home string) (hmProfile, genLink string) {
	t.Helper()
	profilesDir := filepath.Join(home, ".local/state/nix/profiles")
	if err := os.MkdirAll(profilesDir, 0o755); err != nil {
		t.Fatalf("mkdir profiles: %v", err)
	}
	hmProfile = filepath.Join(profilesDir, "home-manager")
	genLink = filepath.Join(profilesDir, "home-manager-195-link")
	if err := os.Symlink("/nix/store/standalone", hmProfile); err != nil {
		t.Fatalf("symlink hm: %v", err)
	}
	if err := os.Symlink("/nix/store/standalone", genLink); err != nil {
		t.Fatalf("symlink genlink: %v", err)
	}
	gcrootsDir := filepath.Join(home, ".local/state/home-manager/gcroots")
	if err := os.MkdirAll(gcrootsDir, 0o755); err != nil {
		t.Fatalf("mkdir gcroots: %v", err)
	}
	if err := os.Symlink("/nix/store/darwin", filepath.Join(gcrootsDir, "current-home")); err != nil {
		t.Fatalf("symlink current-home: %v", err)
	}
	return hmProfile, genLink
}

func TestDeepClean_RemovesOrphanedStandaloneHM(t *testing.T) {
	t.Run("live removes", func(t *testing.T) {
		env, f := deepcleanFixture(t, true)
		hmProfile, genLink := setupOrphanedHM(t, env.Home)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: false, KeepSince: "0d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		if !strings.Contains(buf.String(), "orphaned standalone profile") {
			t.Errorf("output must mention orphaned standalone profile; got:\n%s", buf.String())
		}
		if _, err := os.Lstat(hmProfile); err == nil {
			t.Error("live run must remove home-manager profile symlink")
		}
		if _, err := os.Lstat(genLink); err == nil {
			t.Error("live run must remove home-manager-195-link")
		}
	})
	t.Run("dry-run preserves", func(t *testing.T) {
		env, f := deepcleanFixture(t, false)
		hmProfile, genLink := setupOrphanedHM(t, env.Home)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: true, KeepSince: "0d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		if !strings.Contains(buf.String(), "orphaned standalone profile") {
			t.Errorf("dry-run output must still mention orphaned standalone profile; got:\n%s", buf.String())
		}
		if _, err := os.Lstat(hmProfile); err != nil {
			t.Error("dry-run must NOT remove home-manager profile symlink")
		}
		if _, err := os.Lstat(genLink); err != nil {
			t.Error("dry-run must NOT remove home-manager-195-link")
		}
	})
}

// ─── 8. TestDeepClean_RemovesStaleNixProfiles ───────────────────────────────────

func TestDeepClean_RemovesStaleNixProfiles(t *testing.T) {
	setup := func(t *testing.T, env Env) string {
		t.Helper()
		dir := filepath.Join(env.Home, ".nix-profiles")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir nix-profiles: %v", err)
		}
		old := filepath.Join(dir, "old-profile")
		if err := os.Symlink("/nix/store/old", old); err != nil {
			t.Fatalf("symlink old: %v", err)
		}
		// inject a 30d-old mtime via the lstatModTime seam
		orig := lstatModTime
		stale := time.Now().AddDate(0, 0, -30)
		lstatModTime = func(string) (time.Time, error) { return stale, nil }
		t.Cleanup(func() { lstatModTime = orig })
		return old
	}

	t.Run("live removes", func(t *testing.T) {
		env, f := deepcleanFixture(t, true)
		old := setup(t, env)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: false, KeepSince: "14d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		if _, err := os.Lstat(old); err == nil {
			t.Errorf("live run must remove stale profile; output:\n%s", buf.String())
		}
		if !strings.Contains(buf.String(), "stale profile(s) to remove") {
			t.Errorf("output must list stale profiles; got:\n%s", buf.String())
		}
	})
	t.Run("dry-run preserves", func(t *testing.T) {
		env, f := deepcleanFixture(t, false)
		old := setup(t, env)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: true, KeepSince: "14d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		if _, err := os.Lstat(old); err != nil {
			t.Error("dry-run must NOT remove stale profile")
		}
	})
}

// ─── 9. TestDeepClean_RemovesNHTempRoots ────────────────────────────────────────

func TestDeepClean_RemovesNHTempRoots(t *testing.T) {
	setup := func(t *testing.T, env *Env) string {
		t.Helper()
		tmp := t.TempDir()
		env.TMPDIR = tmp
		nhDir := filepath.Join(tmp, "nh-darwinABCDEF")
		if err := os.MkdirAll(nhDir, 0o755); err != nil {
			t.Fatalf("mkdir nh: %v", err)
		}
		root := filepath.Join(nhDir, "result")
		if err := os.Symlink("/nix/store/nh-out", root); err != nil {
			t.Fatalf("symlink nh root: %v", err)
		}
		return root
	}

	t.Run("live removes", func(t *testing.T) {
		env, f := deepcleanFixture(t, true)
		root := setup(t, &env)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: false, KeepSince: "0d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		if _, err := os.Lstat(root); err == nil {
			t.Errorf("live run must remove nh temp root; output:\n%s", buf.String())
		}
		if !strings.Contains(buf.String(), "temp root(s) to remove") {
			t.Errorf("output must list temp roots; got:\n%s", buf.String())
		}
	})
	t.Run("dry-run preserves", func(t *testing.T) {
		env, f := deepcleanFixture(t, false)
		root := setup(t, &env)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: true, KeepSince: "0d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		if _, err := os.Lstat(root); err != nil {
			t.Error("dry-run must NOT remove nh temp root")
		}
	})
}

// ─── 10. TestDeepClean_NormalHMWhenNotOrphaned ──────────────────────────────────

func TestDeepClean_NormalHMWhenNotOrphaned(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	// HM profile symlink exists but NO current-home gcroot → not orphaned.
	profilesDir := filepath.Join(env.Home, ".local/state/nix/profiles")
	if err := os.MkdirAll(profilesDir, 0o755); err != nil {
		t.Fatalf("mkdir profiles: %v", err)
	}
	hmProfile := filepath.Join(profilesDir, "home-manager")
	if err := os.Symlink("/nix/store/standalone", hmProfile); err != nil {
		t.Fatalf("symlink hm: %v", err)
	}
	// HM profile is treated as a normal profile → script its list-generations.
	f.AddResponse("nix-env", []string{"--profile", hmProfile, "--list-generations"},
		exec.Result{Stdout: []byte("   1   " + daysAgo(1) + " 12:00:00 (current)\n")}, nil)

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: -1,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	if strings.Contains(buf.String(), "orphaned standalone profile") {
		t.Errorf("non-orphaned HM must NOT print orphaned message; got:\n%s", buf.String())
	}
}

// ─── 11. TestDeepClean_KeepSinceOverridesConfig ─────────────────────────────────

func TestDeepClean_KeepSinceOverridesConfig(t *testing.T) {
	env, f := deepcleanFixture(t, true)  // live: --delete-generations actually fires
	writeStoreConfig(t, env, 14, 1, nil) // keep_days=14, keep_count=1
	// Two generations: gen1 50d ago, gen2 current. KeepSince=7d overrides 14d.
	// keep_count from config=1 protects the current; gen1 (50d) is past 7d → pruned.
	profile := makeUserProfile(t, env, f, "fake-user",
		"   1   "+daysAgo(50)+" 12:00:00\n   2   "+daysAgo(1)+" 12:00:00 (current)\n")
	f.AddResponse("nix-env", []string{"--profile", profile, "--delete-generations", "1"},
		exec.Result{}, nil)

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: false, KeepSince: "7d", Keep: -1,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	c := findCall(f.Calls(), "nix-env", "--delete-generations", "1", profile)
	if c == nil {
		t.Errorf("expected --delete-generations 1 for %s; calls:\n%v", profile, f.Calls())
	}
}

// ─── 12. TestDeepClean_ConfigDefaultsProtectByCount ─────────────────────────────

func TestDeepClean_ConfigDefaultsProtectByCount(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	writeStoreConfig(t, env, 14, 3, nil) // keep_count=3
	// 2 generations total, both old; keep_count=3 protects both.
	makeUserProfile(t, env, f, "fake-user",
		"   1   "+daysAgo(100)+" 12:00:00\n   2   "+daysAgo(90)+" 12:00:00 (current)\n")

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "", Keep: -1,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	if hasDeleteGenerations(f.Calls()) {
		t.Error("keep_count=3 must protect both generations; no --delete-generations expected")
	}
	if !strings.Contains(buf.String(), "nothing to prune") {
		t.Errorf("output must contain 'nothing to prune'; got:\n%s", buf.String())
	}
}

// ─── 13. TestDeepClean_ReadsKeepDaysFromConfig ──────────────────────────────────

func TestDeepClean_ReadsKeepDaysFromConfig(t *testing.T) {
	env, f := deepcleanFixture(t, true) // live: --delete-generations actually fires
	writeStoreConfig(t, env, 7, 1, nil) // keep_days=7, keep_count=1
	// gen1 50d ago → past 7d window → pruned; gen2 current → protected.
	profile := makeUserProfile(t, env, f, "fake-user",
		"   1   "+daysAgo(50)+" 12:00:00\n   2   "+daysAgo(1)+" 12:00:00 (current)\n")
	f.AddResponse("nix-env", []string{"--profile", profile, "--delete-generations", "1"},
		exec.Result{}, nil)

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: false, KeepSince: "", Keep: -1,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	c := findCall(f.Calls(), "nix-env", "--delete-generations", "1", profile)
	if c == nil {
		t.Errorf("expected --delete-generations 1 for %s; calls:\n%v", profile, f.Calls())
	}
}

// ─── 14. TestDeepClean_DevboxProjectLabel ───────────────────────────────────────

func TestDeepClean_DevboxProjectLabel(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	projDir := filepath.Join(env.Home, "projects/repo-alpha")
	profileDir := filepath.Join(projDir, ".devbox/nix/profile")
	if err := os.MkdirAll(profileDir, 0o755); err != nil {
		t.Fatalf("mkdir devbox profile: %v", err)
	}
	profile := filepath.Join(profileDir, "default")
	if err := os.Symlink("/nix/store/devbox-out", profile); err != nil {
		t.Fatalf("symlink devbox profile: %v", err)
	}
	searchDir := filepath.Join(env.Home, "projects")
	writeStoreConfigToggles(t, env, true, false, searchDir)
	// Script the project profile's list-generations (no git → no worktree calls).
	f.AddResponse("nix-env", []string{"--profile", profile, "--list-generations"},
		exec.Result{Stdout: []byte("   1   " + daysAgo(1) + " 12:00:00 (current)\n")}, nil)

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: -1,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	out := buf.String()
	if !strings.Contains(out, "~/projects/repo-alpha:") {
		t.Errorf("output must label devbox project as ~/projects/repo-alpha:; got:\n%s", out)
	}
	if regexp.MustCompile(`(?m)^\s+\.devbox:`).MatchString(out) {
		t.Errorf("output must NOT label as .devbox: (label regression); got:\n%s", out)
	}
}

// ─── 15. TestDeepClean_RuntimeRootsAfterGC ──────────────────────────────────────

func TestDeepClean_RuntimeRootsAfterGC(t *testing.T) {
	noSymlinkResolution(t)
	home := t.TempDir()
	f := exec.NewFakeRunner()
	scriptStoreSize(f, "/dev/disk1", "Volume Used Space: 10.0 GB (10737418240 Bytes)")
	scriptStoreSize(f, "/dev/disk1", "Volume Used Space: 9.0 GB (9663676416 Bytes)")
	f.AddResponse("sudo", []string{"nix-store", "--gc"}, exec.Result{}, nil)
	f.AddResponse("nix", []string{"store", "optimise"}, exec.Result{}, nil)
	// runtimeRootsSummary: an lsof-only path → non-empty summary.
	lsofPath := "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app"
	f.AddResponse("nix-store", []string{"--gc", "--print-roots"},
		exec.Result{Stdout: []byte("/proc/123/maps -> " + lsofPath + " {lsof}\n")}, nil)
	f.AddResponse("nix", []string{"path-info", "-S", lsofPath},
		exec.Result{Stdout: []byte(lsofPath + " 1048576\n")}, nil)

	env := Env{Home: home, TMPDIR: t.TempDir()}
	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: false, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	out := buf.String()
	if !strings.Contains(out, "=== Runtime Roots ===") {
		t.Fatalf("output must contain Runtime Roots header; got:\n%s", out)
	}
	idxAfter := strings.Index(out, "Store after:")
	idxRoots := strings.Index(out, "=== Runtime Roots ===")
	if idxAfter < 0 || idxRoots < idxAfter {
		t.Errorf("Runtime Roots must come after Store after:; got:\n%s", out)
	}
	if !strings.Contains(out, "held only by running processes") {
		t.Errorf("output must include runtime roots summary content; got:\n%s", out)
	}
}

// ─── 16. TestDeepClean_GoldenDryRunSummary ──────────────────────────────────────

func TestDeepClean_GoldenDryRunSummary(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	writeStoreConfigToggles(t, env, true, true)

	var buf, errBuf bytes.Buffer
	s := NewWithEnv(f, env)
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	out := buf.String()

	// Lock the entire Summary block (em-dash U+2014, 10-category order,
	// generation(s) literal, blank-line placement).
	wantSummary := "" +
		"=== Summary ===\n" +
		"DRY RUN — no changes made\n" +
		"\n" +
		"Would prune:\n" +
		"  system: 0 generation(s)\n" +
		"  home-manager: 0 generation(s)\n" +
		"  user-profiles: 0 generation(s)\n" +
		"  devbox-global: 0 generation(s)\n" +
		"  devbox-util: 0 generation(s)\n" +
		"  devbox-projects: 0 generation(s)\n" +
		"  flox-temp-dirs: 0 generation(s)\n" +
		"  result-symlinks: 0 generation(s)\n" +
		"  stale-nix-profiles: 0 generation(s)\n" +
		"  nh-temp-roots: 0 generation(s)\n" +
		"\n" +
		"Reclaimable estimate (dead paths):\n" +
		"0 B\n"

	idx := strings.Index(out, "=== Summary ===")
	if idx < 0 {
		t.Fatalf("no Summary section in output:\n%s", out)
	}
	gotSummary := out[idx:]
	if gotSummary != wantSummary {
		t.Errorf("summary mismatch.\nWANT:\n%q\n\nGOT:\n%q", wantSummary, gotSummary)
	}
}

// ─── 17. TestDeepClean_GoldenLiveSummary ────────────────────────────────────────

// TestDeepClean_GoldenLiveSummary locks the exact bytes of the live-run summary
// block (from "=== Summary ===" onward). Two sub-cases:
//
//   - empty runtime-roots: runtimeRootsSummary returns ""; the header must be
//     the last line with no trailing blank line (Fix 1 regression guard).
//   - non-empty runtime-roots: the summary line follows the header with no blank
//     between them.
func TestDeepClean_GoldenLiveSummary(t *testing.T) {
	// goldenSummaryTail builds a FakeRunner scripted for a live run and returns
	// the output slice starting at "=== Summary ===".
	var goldenSummaryTailToggles func(t *testing.T, tools bool, printRootsStdout string, extraScript func(*exec.FakeRunner)) string
	goldenSummaryTail := func(t *testing.T, printRootsStdout string, extraScript func(*exec.FakeRunner)) string {
		t.Helper()
		return goldenSummaryTailToggles(t, true, printRootsStdout, extraScript)
	}
	goldenSummaryTailToggles = func(t *testing.T, tools bool, printRootsStdout string, extraScript func(*exec.FakeRunner)) string {
		t.Helper()
		f := exec.NewFakeRunner()
		// storeSize BEFORE gc: 12 GB
		scriptStoreSize(f, "/dev/disk1", "Volume Used Space: 12.0 GB (12884901888 Bytes)")
		// storeSize AFTER gc: 8 GB — distinct values prove FIFO ordering.
		scriptStoreSize(f, "/dev/disk1", "Volume Used Space: 8.0 GB (8589934592 Bytes)")
		f.AddResponse("sudo", []string{"nix-store", "--gc"}, exec.Result{}, nil)
		f.AddResponse("nix", []string{"store", "optimise"}, exec.Result{}, nil)
		f.AddResponse("nix-store", []string{"--gc", "--print-roots"},
			exec.Result{Stdout: []byte(printRootsStdout)}, nil)
		if extraScript != nil {
			extraScript(f)
		}

		home := t.TempDir()
		env := Env{Home: home, TMPDIR: t.TempDir()}
		writeStoreConfigToggles(t, env, tools, tools)
		var buf, errBuf bytes.Buffer
		s := NewWithEnv(f, env)
		if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
			DryRun: false, KeepSince: "0d", Keep: 0,
		}); err != nil {
			t.Fatalf("DeepClean: %v", err)
		}
		out := buf.String()
		idx := strings.Index(out, "=== Summary ===")
		if idx < 0 {
			t.Fatalf("no Summary section in output:\n%s", out)
		}
		return out[idx:]
	}

	t.Run("empty runtime-roots", func(t *testing.T) {
		noSymlinkResolution(t)
		// print-roots returns nothing → runtimeRootsSummary == "" → no trailing blank line.
		got := goldenSummaryTail(t, "", nil)

		want := "" +
			"=== Summary ===\n" +
			"Store before: 12.0 GiB\n" +
			"Store after:  8.0 GiB\n" +
			"\n" +
			"Pruned generations:\n" +
			"  system: 0 generation(s)\n" +
			"  home-manager: 0 generation(s)\n" +
			"  user-profiles: 0 generation(s)\n" +
			"  devbox-global: 0 generation(s)\n" +
			"  devbox-util: 0 generation(s)\n" +
			"  devbox-projects: 0 generation(s)\n" +
			"  flox-temp-dirs: 0 generation(s)\n" +
			"  result-symlinks: 0 generation(s)\n" +
			"  stale-nix-profiles: 0 generation(s)\n" +
			"  nh-temp-roots: 0 generation(s)\n" +
			"\n" +
			"=== Runtime Roots ===\n"

		if got != want {
			t.Errorf("live summary (empty roots) mismatch.\nWANT:\n%q\n\nGOT:\n%q", want, got)
		}
	})

	t.Run("tools disabled", func(t *testing.T) {
		noSymlinkResolution(t)
		got := goldenSummaryTailToggles(t, false, "", nil)
		want := "" +
			"=== Summary ===\n" +
			"Store before: 12.0 GiB\n" +
			"Store after:  8.0 GiB\n" +
			"\n" +
			"Pruned generations:\n" +
			"  system: 0 generation(s)\n" +
			"  home-manager: 0 generation(s)\n" +
			"  user-profiles: 0 generation(s)\n" +
			"  result-symlinks: 0 generation(s)\n" +
			"  stale-nix-profiles: 0 generation(s)\n" +
			"  nh-temp-roots: 0 generation(s)\n" +
			"\n" +
			"=== Runtime Roots ===\n"
		if got != want {
			t.Errorf("live summary (tools off) mismatch.\nWANT:\n%q\n\nGOT:\n%q", want, got)
		}
	})

	t.Run("non-empty runtime-roots", func(t *testing.T) {
		noSymlinkResolution(t)
		lsofPath := "/nix/store/aaa-app"
		// One lsof-only root + one file root (non-lsof); only aaa-app ends up in lsofOnly.
		printRoots := "/proc/123/maps -> " + lsofPath + " {lsof}\n" +
			"/nix/var/nix/gcroots/auto/abc -> /nix/store/bbb-pkg\n"
		extra := func(f *exec.FakeRunner) {
			f.AddResponse("nix", []string{"path-info", "-S", lsofPath},
				exec.Result{Stdout: []byte(lsofPath + " 1048576\n")}, nil)
		}
		got := goldenSummaryTail(t, printRoots, extra)

		// Locate the header and assert no blank line between header and summary.
		headerLine := "=== Runtime Roots ===\n"
		idxHeader := strings.Index(got, headerLine)
		if idxHeader < 0 {
			t.Fatalf("Runtime Roots header not found; got:\n%q", got)
		}
		afterHeader := got[idxHeader+len(headerLine):]
		// The very next line must contain the summary content, not be blank.
		if strings.HasPrefix(afterHeader, "\n") {
			t.Errorf("blank line after Runtime Roots header (Fix 1 regression); got tail:\n%q", afterHeader)
		}
		if !strings.Contains(afterHeader, "held only by running processes") {
			t.Errorf("expected runtime roots summary after header; got tail:\n%q", afterHeader)
		}
	})
}

// ─── 18. TestDeepClean_Flox* ─────────────────────────────────────────────────
//
// Flox has no local generation history to prune (see flox.go); these tests
// cover the report-only "=== Flox ===" section instead of a prune count.

// floxSection extracts the body of the "=== Flox ===" section (between its
// header and the next blank line) from a DeepClean output string.
func floxSection(t *testing.T, out string) string {
	t.Helper()
	idx := strings.Index(out, "=== Flox ===\n")
	if idx < 0 {
		t.Fatalf("no Flox section in output:\n%s", out)
	}
	rest := out[idx+len("=== Flox ===\n"):]
	end := strings.Index(rest, "\n\n")
	if end < 0 {
		t.Fatalf("Flox section has no trailing blank line; got:\n%s", rest)
	}
	return rest[:end]
}

func TestDeepClean_FloxNotInstalledNoSearchDirs(t *testing.T) {
	env, f := deepcleanFixture(t, false) // dry-run: no extra Flox calls needed
	writeStoreConfigToggles(t, env, false, true)
	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxSection(t, buf.String())
	if got != "  (not installed)" {
		t.Fatalf("Flox section = %q, want %q", got, "  (not installed)")
	}
}

func TestDeepClean_FloxGlobalDataInstalledNoSearchDirs(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	writeStoreConfigToggles(t, env, false, true)
	shareDir := filepath.Join(env.Home, ".local/share/flox")
	if err := os.MkdirAll(shareDir, 0o755); err != nil {
		t.Fatal(err)
	}
	f.AddResponse("du", []string{"-sk", shareDir},
		exec.Result{Stdout: []byte("48\t" + shareDir + "\n")}, nil)

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxSection(t, buf.String())
	want := "" +
		"  Global data (~/.local/share/flox + ~/.cache/flox): 48.0 KiB\n" +
		"  (no search dirs configured)\n" +
		"  nothing to prune: Flox keeps no local generation history --\n" +
		"    `flox generations` is FloxHub-only, and each environment's current\n" +
		"    build is already GC-rooted via .flox/run/<system>.<name>"
	if got != want {
		t.Fatalf("Flox section mismatch.\nWANT:\n%q\n\nGOT:\n%q", want, got)
	}
}

func TestDeepClean_FloxEnvironmentUnderSearchDirs(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	searchDir := filepath.Join(env.Home, "projects")
	proj := filepath.Join(searchDir, "myapp")
	floxDir := filepath.Join(proj, ".flox")
	if err := os.MkdirAll(floxDir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeStoreConfigToggles(t, env, false, true, searchDir)
	f.AddResponse("du", []string{"-sk", floxDir},
		exec.Result{Stdout: []byte("464\t" + floxDir + "\n")}, nil)

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxSection(t, buf.String())
	want := "" +
		"  ~/projects/myapp: 464.0 KiB\n" +
		"  nothing to prune: Flox keeps no local generation history --\n" +
		"    `flox generations` is FloxHub-only, and each environment's current\n" +
		"    build is already GC-rooted via .flox/run/<system>.<name>"
	if got != want {
		t.Fatalf("Flox section mismatch.\nWANT:\n%q\n\nGOT:\n%q", want, got)
	}
}

func TestDeepClean_FloxSearchDirsConfiguredNoEnvironmentsFound(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	searchDir := filepath.Join(env.Home, "projects")
	if err := os.MkdirAll(searchDir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeStoreConfigToggles(t, env, false, true, searchDir)

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxSection(t, buf.String())
	if !strings.HasPrefix(got, "  no .flox environments found under search dirs\n") {
		t.Fatalf("Flox section = %q, want it to start with the no-environments line", got)
	}
}

func TestDeepClean_FloxDuFailureShowsUnknown(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	searchDir := filepath.Join(env.Home, "projects")
	proj := filepath.Join(searchDir, "myapp")
	floxDir := filepath.Join(proj, ".flox")
	if err := os.MkdirAll(floxDir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeStoreConfigToggles(t, env, false, true, searchDir)
	f.AddResponse("du", []string{"-sk", floxDir}, exec.Result{ExitCode: 1}, errors.New("du: denied"))

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxSection(t, buf.String())
	if !strings.HasPrefix(got, "  ~/projects/myapp: unknown\n") {
		t.Fatalf("Flox section = %q, want it to start with the unknown-size line", got)
	}
}

// ─── 19. TestDeepClean_FloxTempDirs* ─────────────────────────────────────────
//
// Distinct from the Flox section above: these ARE pruned (bead pg2-td8ut).

// floxTempDirsSection extracts the body of the "=== Flox Temp Dirs ===" section.
func floxTempDirsSection(t *testing.T, out string) string {
	t.Helper()
	idx := strings.Index(out, "=== Flox Temp Dirs ===\n")
	if idx < 0 {
		t.Fatalf("no Flox Temp Dirs section in output:\n%s", out)
	}
	rest := out[idx+len("=== Flox Temp Dirs ===\n"):]
	end := strings.Index(rest, "\n\n")
	if end < 0 {
		t.Fatalf("Flox Temp Dirs section has no trailing blank line; got:\n%s", rest)
	}
	return rest[:end]
}

func TestDeepClean_FloxTempDirs_NothingToClean(t *testing.T) {
	env, f := deepcleanFixture(t, false) // no ~/.cache/flox/process at all
	writeStoreConfigToggles(t, env, false, true)
	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxTempDirsSection(t, buf.String())
	if got != "  nothing to clean" {
		t.Fatalf("Flox Temp Dirs section = %q, want %q", got, "  nothing to clean")
	}
}

func TestDeepClean_FloxTempDirs_DryRunReportsWithoutDeleting(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	writeStoreConfigToggles(t, env, false, true)
	procDir := filepath.Join(env.Home, ".cache/flox/process")
	stale := filepath.Join(procDir, ".tmpAbCdEf")
	if err := os.MkdirAll(stale, 0o755); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-30 * 24 * time.Hour)
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "14d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	got := floxTempDirsSection(t, buf.String())
	want := "  1 orphaned activation temp dir(s) to remove:\n    .tmpAbCdEf"
	if got != want {
		t.Fatalf("Flox Temp Dirs section mismatch.\nWANT:\n%q\n\nGOT:\n%q", want, got)
	}
	if _, err := os.Stat(stale); err != nil {
		t.Errorf("dry-run must NOT delete %s; stat error: %v", stale, err)
	}
	out := buf.String()
	idx := strings.Index(out, "=== Summary ===")
	if !strings.Contains(out[idx:], "flox-temp-dirs: 1 generation(s)") {
		t.Errorf("Summary must report flox-temp-dirs: 1 generation(s); got:\n%s", out[idx:])
	}
}

func TestDeepClean_FloxTempDirs_LiveRunDeletes(t *testing.T) {
	env, f := deepcleanFixture(t, true)
	writeStoreConfigToggles(t, env, false, true)
	procDir := filepath.Join(env.Home, ".cache/flox/process")
	stale := filepath.Join(procDir, ".tmpAbCdEf")
	if err := os.MkdirAll(stale, 0o755); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-30 * 24 * time.Hour)
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: false, KeepSince: "14d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Errorf("live run must delete %s; stat err = %v", stale, err)
	}
	out := buf.String()
	idx := strings.Index(out, "=== Summary ===")
	if !strings.Contains(out[idx:], "flox-temp-dirs: 1 generation(s)") {
		t.Errorf("Summary must report flox-temp-dirs: 1 generation(s); got:\n%s", out[idx:])
	}
}

func TestDeepClean_FloxTempDirs_YoungAndNonEmptyDirsAreProtected(t *testing.T) {
	env, f := deepcleanFixture(t, true)
	writeStoreConfigToggles(t, env, false, true)
	procDir := filepath.Join(env.Home, ".cache/flox/process")

	young := filepath.Join(procDir, ".tmpYoung1")
	if err := os.MkdirAll(young, 0o755); err != nil {
		t.Fatal(err)
	} // mtime is "now" -- protected by keepDays.

	nonEmpty := filepath.Join(procDir, ".tmpBusy01")
	if err := os.MkdirAll(nonEmpty, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(nonEmpty, "state.json"), []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-100 * 24 * time.Hour)
	if err := os.Chtimes(nonEmpty, old, old); err != nil {
		t.Fatal(err)
	} // old but non-empty -- must never be touched.

	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: false, KeepSince: "14d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	if _, err := os.Stat(young); err != nil {
		t.Errorf("young empty dir must be protected; stat error: %v", err)
	}
	if _, err := os.Stat(nonEmpty); err != nil {
		t.Errorf("non-empty dir must never be removed; stat error: %v", err)
	}
	got := floxTempDirsSection(t, buf.String())
	if got != "  nothing to clean" {
		t.Fatalf("Flox Temp Dirs section = %q, want %q (both entries protected)", got, "  nothing to clean")
	}
}

// TestDeepClean_FloxNotInPrunedCategories locks that "flox" never appears in
// the Summary's prune-count block -- it is report-only and has no generation
// count to prune (a regression guard against accidentally wiring it into
// prunedCategories).
func TestDeepClean_FloxNotInPrunedCategories(t *testing.T) {
	env, f := deepcleanFixture(t, false)
	s := NewWithEnv(f, env)
	var buf, errBuf bytes.Buffer
	if err := s.DeepClean(context.Background(), &buf, &errBuf, DeepCleanOptions{
		DryRun: true, KeepSince: "0d", Keep: 0,
	}); err != nil {
		t.Fatalf("DeepClean: %v", err)
	}
	out := buf.String()
	idx := strings.Index(out, "=== Summary ===")
	if idx < 0 {
		t.Fatalf("no Summary section in output:\n%s", out)
	}
	if strings.Contains(out[idx:], "flox:") {
		t.Errorf("Summary must not list a flox prune count; got:\n%s", out[idx:])
	}
}
