package workspace

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/eventlog"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry/telemetrytest"
)

const gi = uint64(1) << 30

// headRunner answers git rev-parse with a changeable head so a test can make the
// applied state stale.
type headRunner struct {
	*asUserFake
	head atomic.Value
}

func (h *headRunner) Run(ctx context.Context, name string, args []string, opts exec.RunOptions) (exec.Result, error) {
	if name == "git" {
		for _, a := range args {
			if a == "rev-parse" {
				h.mu.Lock()
				h.calls = append(h.calls, exec.Call{Name: name, Args: args, Opts: opts})
				h.mu.Unlock()
				return exec.Result{Stdout: []byte(h.head.Load().(string) + "\n")}, nil
			}
		}
	}
	return h.asUserFake.Run(ctx, name, args, opts)
}

type guardEnv struct {
	t     *testing.T
	w     *Workspace
	f     *headRunner
	logs  string
	steps []string
}

func newGuardEnv(t *testing.T) *guardEnv {
	t.Helper()
	t.Setenv("XDG_DATA_HOME", t.TempDir())
	root := t.TempDir()
	mkRepoDir(t, root, "leaf")
	writeFile(t, filepath.Join(root, "pn-workspace.toml"), asUserTOML)
	mkRepoDir(t, root, "dep")
	trustWS(t, root)
	store := t.TempDir()
	hr := &headRunner{asUserFake: &asUserFake{t: t, sys: newFakeSystem(t, store, fakeHash)}}
	hr.head.Store("h1")
	w, err := Open(root, hr)
	if err != nil {
		t.Fatal(err)
	}
	w.hostnameFn = func() string { return asUserHost }
	installAsUserSeams(w, store)
	e := &guardEnv{t: t, w: w, f: hr, logs: applyLogDir()}
	w.stepRecorder = func(_ string, shared bool, step string) {
		if !shared {
			e.steps = append(e.steps, step)
		}
	}
	return e
}

func (e *guardEnv) enable(mode string, free func(string) (uint64, error)) {
	cfg := DefaultDiskGuardConfig()
	cfg.Mode = mode
	cfg.FreeBytes = free
	e.w.EnableDiskGuard(cfg)
}

func fixedFree(n uint64) func(string) (uint64, error) {
	return func(string) (uint64, error) { return n, nil }
}

func (e *guardEnv) build() (string, error) {
	var out bytes.Buffer
	err := e.w.Build(context.Background(), &out, BuildOptions{Builder: "darwin-rebuild"})
	return out.String(), err
}

func (e *guardEnv) apply(force bool) (string, error) {
	var out bytes.Buffer
	err := e.w.Apply(context.Background(), &out, ApplyOptions{Builder: "darwin-rebuild", Force: force})
	return out.String(), err
}

func (e *guardEnv) calls(name string) int {
	n := 0
	for _, c := range e.f.Calls() {
		if c.Name == name {
			n++
		}
	}
	return n
}

// Calls snapshots the recorded calls.
func (h *headRunner) Calls() []exec.Call {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]exec.Call{}, h.calls...)
}

func (e *guardEnv) logFiles(prefix string) []string {
	m, _ := filepath.Glob(filepath.Join(e.logs, prefix+"*.log"))
	return m
}

// trailer returns the `disk:` line of the newest log with prefix ("" if none).
func (e *guardEnv) diskLine(prefix string) string {
	fs := e.logFiles(prefix)
	if len(fs) == 0 {
		e.t.Fatalf("no %s log", prefix)
	}
	data, _ := os.ReadFile(fs[len(fs)-1])
	for _, l := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(l, "disk: ") {
			return l
		}
	}
	return ""
}

func refused(t *testing.T, err error) *DiskHeadroomError {
	t.Helper()
	var he *DiskHeadroomError
	if !errors.As(err, &he) {
		t.Fatalf("want *DiskHeadroomError, got %v", err)
	}
	return he
}

// writeRunLog writes a retained-log fixture with a disk: trailer line.
func writeRunLog(t *testing.T, name string, beforeGiB, minGiB uint64, withTrailer bool) {
	t.Helper()
	dir := applyLogDir()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	verb := "build"
	if strings.HasPrefix(name, "apply-") {
		verb = "apply"
	}
	disk := fmt.Sprintf("disk: free_before_bytes=%d free_min_bytes=%d free_after_bytes=%d required_bytes=1 allowance_source=default verdict=ok\n", beforeGiB*gi, minGiB*gi, minGiB*gi)
	body := "--== pn " + verb + " log ==--\nlog_format: 3\n--== output ==--\nhello\n"
	if withTrailer {
		body += "--== pn " + verb + " end ==--\nresult: success\n" + disk
	} else if beforeGiB > 0 {
		body += disk
	}
	if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestDiskGuard_BuildRefusedBelowRequired(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, fixedFree(21*gi))
	_, err := e.build()
	he := refused(t, err)
	if he.Free != 21*gi || he.Required != 34*gi {
		t.Errorf("free/required = %d/%d", he.Free/gi, he.Required/gi)
	}
	if n := e.calls("darwin-rebuild"); n != 0 {
		t.Errorf("darwin-rebuild ran %d times", n)
	}
	if fs := e.logFiles("build-"); len(fs) != 0 {
		t.Errorf("a refused build must leave no log: %v", fs)
	}
	for _, want := range []string{"refused (exit 73)", "21 GiB free", "needs 34 GiB", "floor 12 GiB + growth allowance 22 GiB: the default", "pn store audit", "--allow-low-disk"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("message lacks %q: %s", want, err)
		}
	}
}

func TestDiskGuard_ExactlyRequiredProceeds(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, fixedFree(34*gi))
	if _, err := e.build(); err != nil {
		t.Fatalf("exactly the required free space must proceed: %v", err)
	}
	if !strings.Contains(e.diskLine("build-"), "verdict=ok") {
		t.Errorf("trailer = %q", e.diskLine("build-"))
	}
}

func TestDiskGuard_ApplyRefusedBeforeSudo(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, fixedFree(8*gi))
	_, err := e.apply(true)
	_ = refused(t, err)
	if n := e.calls("sudo"); n != 0 {
		t.Errorf("sudo ran %d times before the refusal", n)
	}
	if fs := e.logFiles("apply-"); len(fs) != 0 {
		t.Errorf("a refused apply must leave no log: %v", fs)
	}
}

// Negative control: an unchanged apply is skipped before the guard measures.
func TestDiskGuard_UnchangedApplyNotGated(t *testing.T) {
	e := newGuardEnv(t)
	if _, err := e.apply(true); err != nil { // guard disabled: records the applied state
		t.Fatalf("seed apply: %v", err)
	}
	e.enable(DiskGuardRefuse, func(string) (uint64, error) {
		t.Fatal("an unchanged apply must not read free space")
		return 0, nil
	})
	out, err := e.apply(false)
	if err != nil || !strings.Contains(out, "Skipping rebuild") {
		t.Fatalf("err=%v out=%s", err, out)
	}
}

func TestDiskGuard_BuildWhenApplyWouldSkipNotRefused(t *testing.T) {
	e := newGuardEnv(t)
	if _, err := e.apply(true); err != nil {
		t.Fatalf("seed apply: %v", err)
	}
	e.enable(DiskGuardRefuse, fixedFree(8*gi))
	if _, err := e.build(); err != nil {
		t.Fatalf("build where apply would skip must run: %v", err)
	}
	if got := e.diskLine("build-"); !strings.Contains(got, "verdict=skipped_unchanged") {
		t.Errorf("trailer = %q", got)
	}
	// Control: after a head change apply would rebuild, so the build is refused.
	e.f.head.Store("h2")
	_, err := e.build()
	_ = refused(t, err)
}

func TestDiskGuard_DisabledNeverMeasures(t *testing.T) {
	e := newGuardEnv(t)
	if _, err := e.build(); err != nil {
		t.Fatal(err)
	}
	if e.w.DiskGuardEnabled() {
		t.Fatal("guard must be off unless production enables it")
	}
	found := false
	for _, s := range e.steps {
		found = found || s == stepDiskHeadroom
	}
	if !found {
		t.Errorf("disk_headroom must be recorded even when disabled: %v", e.steps)
	}
	if got := e.diskLine("build-"); got != "" {
		t.Errorf("a disabled guard writes no disk: line, got %q", got)
	}
}

func TestDiskGuard_TrailerRecordsDrop(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		e := newGuardEnv(t)
		defer e.w.Close() // the worker pool's goroutines must not outlive the bubble
		var mu sync.Mutex
		seq := []uint64{40 * gi, 25 * gi, 18 * gi, 30 * gi}
		i := 0
		e.enable(DiskGuardRefuse, func(string) (uint64, error) {
			mu.Lock()
			defer mu.Unlock()
			v := seq[min(i, len(seq)-1)]
			i++
			return v, nil
		})
		e.f.build = func(context.Context, exec.RunOptions) (exec.Result, error) {
			time.Sleep(40 * time.Second)
			return exec.Result{}, nil
		}
		tel, rec := telemetrytest.New()
		ctx := telemetry.WithTelemetry(context.Background(), tel)
		var out bytes.Buffer
		if err := e.w.Build(ctx, &out, BuildOptions{Builder: "darwin-rebuild"}); err != nil {
			t.Fatal(err)
		}
		want := fmt.Sprintf("disk: free_before_bytes=%d free_min_bytes=%d free_after_bytes=%d required_bytes=%d allowance_source=default verdict=ok",
			40*gi, 18*gi, 30*gi, 34*gi)
		if got := e.diskLine("build-"); got != want {
			t.Errorf("disk line:\n got %q\nwant %q", got, want)
		}
		data, _ := os.ReadFile(e.logFiles("build-")[0])
		if !strings.Contains(string(data), "log_format: 3\n") {
			t.Error("log_format must be 3")
		}
		spans := rec.ByName(telemetry.SpanRepo)
		if len(spans) != 1 {
			t.Fatalf("spans = %d", len(spans))
		}
		got := map[string]any{}
		for _, a := range spans[0].Attributes() {
			got[string(a.Key)] = a.Value.AsInterface()
		}
		if got[telemetry.AttrDiskFreeMin] != int64(18*gi) || got[telemetry.AttrDiskVerdict] != "ok" || got[telemetry.AttrDiskRequired] != int64(34*gi) {
			t.Errorf("span attributes = %v", got)
		}
		// synctest.Test fails the test if the sampler goroutine leaked.
	})
}

func TestDiskGuard_AllowanceFromRecentRuns(t *testing.T) {
	e := newGuardEnv(t)
	writeRunLog(t, "build-20261201T100000Z-1.log", 50, 45, true)
	writeRunLog(t, "apply-20261201T110000Z-2.log", 50, 25, true)
	writeRunLog(t, "build-20261201T120000Z-3.log", 50, 38, true)
	e.enable(DiskGuardRefuse, fixedFree(36*gi))
	_, err := e.build()
	he := refused(t, err)
	if he.Required != 37*gi || he.AllowanceSource != allowanceSourceCalibrated {
		t.Errorf("required=%d source=%s", he.Required/gi, he.AllowanceSource)
	}
	if !strings.Contains(err.Error(), "apply-20261201T110000Z-2.log") {
		t.Errorf("message must name the 25 GiB log: %s", err)
	}
}

func TestDiskGuard_AllowanceCapped(t *testing.T) {
	e := newGuardEnv(t)
	writeRunLog(t, "build-20261201T100000Z-1.log", 90, 30, true)
	e.enable(DiskGuardRefuse, fixedFree(39*gi))
	_, err := e.build()
	he := refused(t, err)
	if he.Required != 40*gi || he.AllowanceSource != allowanceSourceCapped {
		t.Errorf("required=%d source=%s", he.Required/gi, he.AllowanceSource)
	}
	if !strings.Contains(err.Error(), "capped at 28 GiB") {
		t.Errorf("message: %s", err)
	}
	e.enable(DiskGuardRefuse, fixedFree(40*gi))
	if _, err := e.build(); err != nil {
		t.Fatalf("exactly the capped requirement must proceed: %v", err)
	}
	if !strings.Contains(e.diskLine("build-"), "allowance_source=capped") {
		t.Errorf("trailer = %q", e.diskLine("build-"))
	}
}

func TestDiskGuard_AllowanceIgnoresLogsWithoutDiskLine(t *testing.T) {
	e := newGuardEnv(t)
	writeRunLog(t, "build-20261201T100000Z-1.log", 0, 0, true) // trailer, no disk: line
	e.enable(DiskGuardRefuse, fixedFree(33*gi))
	_, err := e.build()
	if he := refused(t, err); he.Required != 34*gi || he.AllowanceSource != allowanceSourceDefault {
		t.Errorf("required=%d source=%s", he.Required/gi, he.AllowanceSource)
	}
}

func TestDiskGuard_AllowanceIgnoresDiskLineOutsideTrailer(t *testing.T) {
	e := newGuardEnv(t)
	writeRunLog(t, "build-20261201T100000Z-1.log", 90, 10, false) // disk: line in the output, no trailer
	e.enable(DiskGuardRefuse, fixedFree(33*gi))
	_, err := e.build()
	if he := refused(t, err); he.Required != 34*gi {
		t.Errorf("required=%d", he.Required/gi)
	}
}

func TestDiskGuard_AllowanceOnlyNewestTenRuns(t *testing.T) {
	e := newGuardEnv(t)
	// The 11th-newest by TIME has an 80 GiB drop; its name sorts AFTER the others.
	writeRunLog(t, "build-20261101T000000Z-9.log", 100, 20, true)
	for i := 0; i < 10; i++ {
		prefix := "apply-"
		if i%2 == 0 {
			prefix = "build-"
		}
		writeRunLog(t, fmt.Sprintf("%s202612%02dT000000Z-%d.log", prefix, i+1, i), 50, 49, true)
	}
	e.enable(DiskGuardRefuse, fixedFree(34*gi))
	if _, err := e.build(); err != nil {
		t.Fatalf("an 11th-newest drop must be ignored: %v", err)
	}
}

func TestDiskGuard_WarnModeProceeds(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardWarn, fixedFree(8*gi))
	out, err := e.build()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, "warning:") || !strings.Contains(e.diskLine("build-"), "verdict=warned") {
		t.Errorf("out=%q line=%q", out, e.diskLine("build-"))
	}
}

func TestDiskGuard_OffModeNeverMeasures(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardOff, func(string) (uint64, error) {
		t.Fatal("off must not measure")
		return 0, nil
	})
	if _, err := e.build(); err != nil {
		t.Fatal(err)
	}
	if got := e.diskLine("build-"); got != "disk: verdict=off" {
		t.Errorf("trailer = %q", got)
	}
}

func TestDiskGuard_StatfsErrorFailsOpen(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, func(string) (uint64, error) { return 0, errors.New("boom") })
	out, err := e.build()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(out, "warning:") != 1 || !strings.Contains(e.diskLine("build-"), "verdict=unknown") {
		t.Errorf("out=%q line=%q", out, e.diskLine("build-"))
	}
}

func TestDiskGuard_OverrideNeedsAllowAndConfirm(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, fixedFree(8*gi))
	e.w.SetDiskConfirm(func(*DiskHeadroomError) bool { return true })
	// Confirm alone (no AllowLowDisk) never overrides.
	if _, err := e.build(); err == nil {
		t.Fatal("confirm without the flag must still refuse")
	}
	var out bytes.Buffer
	if err := e.w.Build(context.Background(), &out, BuildOptions{Builder: "darwin-rebuild", AllowLowDisk: true}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(e.diskLine("build-"), "verdict=overridden") {
		t.Errorf("trailer = %q", e.diskLine("build-"))
	}
	e.w.SetDiskConfirm(func(*DiskHeadroomError) bool { return false })
	if err := e.w.Build(context.Background(), &out, BuildOptions{Builder: "darwin-rebuild", AllowLowDisk: true}); err == nil {
		t.Fatal("a declined confirmation must keep the refusal")
	}
}

func TestUpgradeOptions_PassesAllowLowDisk(t *testing.T) {
	got := UpgradeOptions{Terminal: "t", AllowLowDisk: true}.applyOptions()
	if !got.AllowLowDisk || got.Terminal != "t" {
		t.Errorf("apply options = %+v", got)
	}
}

func TestDiskGuard_RefusalEmitsEvent(t *testing.T) {
	e := newGuardEnv(t)
	writeRunLog(t, "build-20261201T100000Z-1.log", 90, 70, true)
	e.enable(DiskGuardRefuse, fixedFree(8*gi))
	if _, err := e.build(); err == nil {
		t.Fatal("want refusal")
	}
	data, err := os.ReadFile(eventlog.DefaultPath())
	if err != nil {
		t.Fatal(err)
	}
	var recs []map[string]any
	for _, l := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(l), &m); err != nil {
			t.Fatal(err)
		}
		if m["kind"] == "rebuild_refused" {
			recs = append(recs, m)
		}
	}
	if len(recs) != 1 {
		t.Fatalf("rebuild_refused records = %d", len(recs))
	}
	r := recs[0]
	if r["verb"] != "build" || r["free_bytes"] != float64(8*gi) || r["required_bytes"] != float64(34*gi) ||
		r["allowance_source"] != "default" || r["source_log"] != "" {
		t.Errorf("record = %v", r)
	}
	if _, ok := r["source_log"]; !ok {
		t.Error("source_log must be present")
	}
}

func TestRebuildConfig_Parse(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "rebuild.toml")
	writeFile(t, p, "[disk_guard]\nmode = \"refuse\"\nfloor_gb = 15\ngrowth_allowance_gb = 25\nmax_growth_allowance_gb = 30\nremedy = \"do it\"\n")
	var warn bytes.Buffer
	cfg := LoadDiskGuardConfig(p, &warn)
	if cfg.FloorGB != 15 || cfg.GrowthAllowanceGB != 25 || cfg.MaxGrowthAllowanceGB != 30 || cfg.Remedy != "do it" || warn.Len() != 0 {
		t.Errorf("cfg=%+v warn=%q", cfg, warn.String())
	}
	if c := LoadDiskGuardConfig(filepath.Join(dir, "missing.toml"), &warn); c.FloorGB != DefaultDiskFloorGB || warn.Len() != 0 {
		t.Errorf("missing file: cfg=%+v warn=%q", c, warn.String())
	}
	writeFile(t, p, "[disk_guard\nmode =")
	cfg = LoadDiskGuardConfig(p, &warn)
	if cfg.FloorGB != DefaultDiskFloorGB || strings.Count(warn.String(), "warning:") != 1 {
		t.Errorf("malformed: cfg=%+v warn=%q", cfg, warn.String())
	}
}

func TestRebuildConfig_WeakeningOnlyFromStore(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	storeDir := filepath.Join(dir, "store") + "/"
	if err := os.MkdirAll(storeDir, 0o755); err != nil {
		t.Fatal(err)
	}
	orig := storeConfigPrefix
	storeConfigPrefix = storeDir
	t.Cleanup(func() { storeConfigPrefix = orig })
	const weak = "[disk_guard]\nmode = \"off\"\n"
	outside := filepath.Join(dir, "rebuild.toml")
	writeFile(t, outside, weak)
	var warn bytes.Buffer
	if c := LoadDiskGuardConfig(outside, &warn); c.Mode != DiskGuardRefuse || strings.Count(warn.String(), "warning:") != 1 {
		t.Errorf("outside the store: mode=%s warn=%q", c.Mode, warn.String())
	}
	inside := filepath.Join(storeDir, "rebuild.toml")
	writeFile(t, inside, weak)
	warn.Reset()
	if c := LoadDiskGuardConfig(inside, &warn); c.Mode != DiskGuardOff || warn.Len() != 0 {
		t.Errorf("inside the store: mode=%s warn=%q", c.Mode, warn.String())
	}
	// Strengthening is honoured from anywhere.
	strong := filepath.Join(dir, "strong.toml")
	writeFile(t, strong, "[disk_guard]\nfloor_gb = 20\n")
	warn.Reset()
	if c := LoadDiskGuardConfig(strong, &warn); c.FloorGB != 20 || warn.Len() != 0 {
		t.Errorf("strengthening: floor=%d warn=%q", c.FloorGB, warn.String())
	}
}

// holdOtherRebuild simulates a live rebuild of another process in another root:
// it holds a build lock exclusively and records a different pid.
func holdOtherRebuild(t *testing.T, root string, pid int) (release func()) {
	t.Helper()
	dir, err := rebuildLockDir()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	h, busy, err := tryLock(filepath.Join(dir, buildLockName(root, "t")), lockExclusive)
	if err != nil || busy {
		t.Fatalf("hold lock: busy=%v err=%v", busy, err)
	}
	recordHolder(h, lockHolder{PID: pid, Verb: "build", Root: root, Terminal: "t"})
	t.Cleanup(h.release)
	return h.release
}

func TestDiskGuard_ConcurrentRebuildAddsAllowance(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, fixedFree(50*gi)) // alone: needs 34, concurrent: needs 12+2*22=56
	if n := liveRebuildHolders(); n != 0 {
		t.Fatalf("alone: %d holders", n)
	}
	release := holdOtherRebuild(t, t.TempDir(), os.Getpid()+1)
	_, err := e.build()
	he := refused(t, err)
	if he.Required != 56*gi || he.Concurrent != 1 {
		t.Errorf("required=%d concurrent=%d", he.Required/gi, he.Concurrent)
	}
	release()
	if n := liveRebuildHolders(); n != 0 {
		t.Errorf("released holder still counted: %d", n)
	}
}

func TestDiskGuard_ConcurrentRunExcludedFromCalibration(t *testing.T) {
	e := newGuardEnv(t)
	e.enable(DiskGuardRefuse, fixedFree(80*gi))
	holdOtherRebuild(t, t.TempDir(), os.Getpid()+1)
	if _, err := e.build(); err != nil {
		t.Fatal(err)
	}
	if line := e.diskLine("build-"); !strings.HasSuffix(line, " concurrent=true") {
		t.Fatalf("trailer must mark concurrent: %q", line)
	}
	// Rewrite that log as a big-drop concurrent run: calibration must ignore it.
	f := e.logFiles("build-")[0]
	data, _ := os.ReadFile(f)
	fresh := regexp.MustCompile(`free_min_bytes=\d+`).ReplaceAllString(string(data), fmt.Sprintf("free_min_bytes=%d", 10*gi))
	if err := os.WriteFile(f, []byte(fresh), 0o644); err != nil {
		t.Fatal(err)
	}
	if drop, _ := calibratedDrop(); drop != 0 {
		t.Errorf("concurrent run's drop must be excluded, got %d GiB", drop/gi)
	}
	// Without the marker the same drop would count.
	fresh = strings.Replace(fresh, " concurrent=true", "", 1)
	_ = os.WriteFile(f, []byte(fresh), 0o644)
	if drop, _ := calibratedDrop(); drop != 70*gi {
		t.Errorf("unmarked drop = %d GiB, want 70", drop/gi)
	}
}
