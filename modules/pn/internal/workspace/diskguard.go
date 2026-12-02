package workspace

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/eventlog"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry"
)

// Disk-headroom guard for `pn workspace build`, `apply` and (through apply)
// `upgrade`. A rebuild that starts on a nearly full disk can grow the Nix Store
// by tens of GiB and drive the shared APFS container to zero free, which stalls
// every other writer on the host. The guard refuses to START a rebuild when the
// store volume has less free space than floor_gb plus a growth allowance (a
// default, raised to the largest free-space drop seen in the newest run logs and
// capped), and records each run's free-space drop in the run-log trailer so the
// allowance is calibrated from measured runs.
//
// The guard is OFF unless production calls EnableDiskGuard, so workspace unit
// tests never read the host's disk or config. It is a pinned verb-specific step
// (stepDiskHeadroom): recorded unconditionally by both verbs, measured only when
// enabled. It never stops a running build.

// DiskHeadroomExitCode is the exit status of a build/apply refused for lack of
// disk headroom (sysexits EX_CANTCREAT). It differs from LockBusyExitCode (75):
// the documented caller action for 75 is "wait or pass --wait", which can never
// fix a disk.
const DiskHeadroomExitCode = 73

// Guard modes.
const (
	DiskGuardRefuse = "refuse"
	DiskGuardWarn   = "warn"
	DiskGuardOff    = "off"
)

// Built-in guard defaults (see the design: floor is the host sensor's tight
// edge, the allowance is the largest measured drop rounded up, the cap keeps
// floor+cap at the sensor's "plenty" edge so the guard cannot refuse forever).
const (
	DefaultDiskFloorGB               = 12
	DefaultDiskGrowthGB              = 22
	DefaultDiskMaxGrowthGB           = 28
	DefaultDiskRemedy                = "pn store audit"
	diskCalibrationRuns              = 10
	allowanceSourceDefault           = "default"
	allowanceSourceCalibrated        = "calibrated"
	allowanceSourceCapped            = "capped"
	verdictOK                        = "ok"
	verdictWarned                    = "warned"
	verdictOverridden                = "overridden"
	verdictUnknown                   = "unknown"
	verdictSkippedUnchanged          = "skipped_unchanged"
	verdictOff                       = "off"
	gib                       uint64 = 1 << 30
	diskLogLinePrefix                = "disk: "
	diskLogTimeLayout                = "20060102T150405Z"
)

// diskSampleInterval is how often the sampler reads free space during a build; a
// test seam.
var diskSampleInterval = 15 * time.Second

// DiskGuardConfig configures the guard.
type DiskGuardConfig struct {
	Mode                 string // refuse (default), warn or off
	FloorGB              int
	GrowthAllowanceGB    int
	MaxGrowthAllowanceGB int
	Remedy               string
	// FreeBytes returns the bytes available to an unprivileged writer on the
	// volume holding path. nil selects statfs.
	FreeBytes func(path string) (uint64, error)
	// Confirm is consulted only when the guard would refuse and the run was
	// started with AllowLowDisk; true proceeds (verdict overridden). nil means
	// no override.
	Confirm func(*DiskHeadroomError) bool
}

// DefaultDiskGuardConfig returns the built-in defaults.
func DefaultDiskGuardConfig() DiskGuardConfig {
	return DiskGuardConfig{
		Mode:                 DiskGuardRefuse,
		FloorGB:              DefaultDiskFloorGB,
		GrowthAllowanceGB:    DefaultDiskGrowthGB,
		MaxGrowthAllowanceGB: DefaultDiskMaxGrowthGB,
		Remedy:               DefaultDiskRemedy,
	}
}

// defaultFreeBytes is the FreeBytes EnableDiskGuard installs when the config has
// none; the smokeseams build replaces it (asuser_smokeseams.go).
var defaultFreeBytes = statfsFreeBytes

// statfsFreeBytes is the default FreeBytes: statfs Bavail x Bsize.
func statfsFreeBytes(path string) (uint64, error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(path, &st); err != nil {
		return 0, err
	}
	return uint64(st.Bavail) * uint64(st.Bsize), nil //nolint:gosec // statfs counts are non-negative
}

// DiskHeadroomError reports a rebuild refused for lack of free space. It exits
// with DiskHeadroomExitCode (cli.ExitCode).
type DiskHeadroomError struct {
	Verb      string
	Free      uint64
	Required  uint64
	Floor     uint64
	Allowance uint64
	// Concurrent is the number of other live rebuilds the allowance covers.
	Concurrent      int
	Cap             uint64
	AllowanceSource string
	SourceLog       string
	Remedy          string
}

func formatGiB(b uint64) string {
	if b%gib == 0 {
		return fmt.Sprintf("%d GiB", b/gib)
	}
	return fmt.Sprintf("%.1f GiB", float64(b)/float64(gib))
}

func (e *DiskHeadroomError) Error() string {
	var why string
	switch e.AllowanceSource {
	case allowanceSourceCalibrated:
		why = fmt.Sprintf("the largest drop of the last %d runs, %s", diskCalibrationRuns, e.SourceLog)
	case allowanceSourceCapped:
		why = fmt.Sprintf("the largest drop of the last %d runs, %s, capped at %s", diskCalibrationRuns, e.SourceLog, formatGiB(e.Cap))
	default:
		why = "the default"
	}
	if e.Concurrent > 0 {
		why += fmt.Sprintf(", once per rebuild: this one plus %d other live rebuild(s)", e.Concurrent)
	}
	return fmt.Sprintf("pn workspace %s refused (exit %d): the nix store volume (/nix/store) has %s free; a rebuild needs %s "+
		"(floor %s + growth allowance %s: %s). Free space first (%s), then re-run. "+
		"Agents: do not retry; park or escalate (pn-workspace-rules). "+
		"An operator at a terminal may re-run with --allow-low-disk.",
		e.Verb, DiskHeadroomExitCode, formatGiB(e.Free), formatGiB(e.Required),
		formatGiB(e.Floor), formatGiB(e.Allowance), why, e.Remedy)
}

// EnableDiskGuard turns the guard on. Production (openWorkspaceRoot) calls it.
func (ws *Workspace) EnableDiskGuard(cfg DiskGuardConfig) {
	if cfg.FreeBytes == nil {
		cfg.FreeBytes = defaultFreeBytes
	}
	if cfg.Mode == "" {
		cfg.Mode = DiskGuardRefuse
	}
	ws.diskGuard = &cfg
}

// DiskGuardEnabled reports whether EnableDiskGuard was called.
func (ws *Workspace) DiskGuardEnabled() bool { return ws.diskGuard != nil }

// SetDiskConfirm installs the override confirmation (the CLI supplies it when
// stdin is a terminal). It is a no-op while the guard is disabled.
func (ws *Workspace) SetDiskConfirm(f func(*DiskHeadroomError) bool) {
	if ws.diskGuard != nil {
		ws.diskGuard.Confirm = f
	}
}

// diskRun is one run's measurements, shared by the check, the sampler and the
// run-log trailer.
type diskRun struct {
	mu        sync.Mutex
	verdict   string
	source    string
	required  uint64
	measured  bool // free_before is known
	before    uint64
	min       uint64
	after     uint64
	freeBytes func(string) (uint64, error)
	storePath string
	// concurrent is set once another live rebuild (a lock holder other than this
	// process, in any workspace root) is seen at the start, at a sample or at the
	// end of the run: its growth is in this run's drop, so calibration skips it.
	concurrent bool
	liveOthers func() int
	sampleDone chan struct{}
}

func (d *diskRun) observe(free uint64) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if free < d.min {
		d.min = free
	}
	d.after = free
}

// trailerLine renders the `disk:` trailer line (no newline).
func (d *diskRun) trailerLine() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.measured {
		return fmt.Sprintf("%sverdict=%s", diskLogLinePrefix, d.verdict)
	}
	line := fmt.Sprintf("%sfree_before_bytes=%d free_min_bytes=%d free_after_bytes=%d required_bytes=%d allowance_source=%s verdict=%s",
		diskLogLinePrefix, d.before, d.min, d.after, d.required, d.source, d.verdict)
	if d.concurrent {
		line += " concurrent=true"
	}
	return line
}

// noteConcurrent marks the run concurrent when another rebuild is live now.
func (d *diskRun) noteConcurrent() {
	if d.liveOthers == nil || d.liveOthers() == 0 {
		return
	}
	d.mu.Lock()
	d.concurrent = true
	d.mu.Unlock()
}

// liveRebuildHolders counts the distinct live rebuild processes, other than this
// one, holding a pn lock in the lock directory (any workspace root). A lock file
// whose flock cannot be taken shared is held exclusively; a finished holder's
// record is emptied, so only a held lock with a record counts.
func liveRebuildHolders() int {
	dir, err := rebuildLockDir()
	if err != nil {
		return 0
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	pids := map[int]bool{}
	for _, e := range entries {
		n := e.Name()
		if !strings.HasSuffix(n, ".lock") || (!strings.HasPrefix(n, "build-") && !strings.HasPrefix(n, "apply-")) {
			continue
		}
		path := filepath.Join(dir, n)
		h, busy, err := tryLock(path, lockProbe)
		if err != nil {
			continue
		}
		if h != nil {
			h.release()
		}
		if !busy {
			continue
		}
		if rec := readHolder(path); rec != nil && rec.PID != os.Getpid() {
			pids[rec.PID] = true
		}
	}
	return len(pids)
}

func (d *diskRun) telemetry() telemetry.DiskHeadroom {
	d.mu.Lock()
	defer d.mu.Unlock()
	return telemetry.DiskHeadroom{
		FreeBefore: d.before, FreeMin: d.min, FreeAfter: d.after,
		Required: d.required, AllowanceSource: d.source, Verdict: d.verdict,
	}
}

// startSampler reads free space every diskSampleInterval for the duration of the
// build and returns the function that stops it (joining the goroutine and taking
// a final reading). It is a no-op for an unmeasured run.
func (d *diskRun) startSampler() (stop func()) {
	if d == nil || !d.measured {
		return func() {}
	}
	done := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		t := time.NewTicker(diskSampleInterval)
		defer t.Stop()
		for {
			select {
			case <-done:
				return
			case <-t.C:
				if free, err := d.freeBytes(d.storePath); err == nil {
					d.observe(free)
				}
				d.noteConcurrent()
			}
		}
	}()
	return func() {
		close(done)
		wg.Wait()
		d.noteConcurrent()
		if free, err := d.freeBytes(d.storePath); err == nil {
			d.observe(free)
		}
	}
}

// diskAllowance computes the growth allowance in bytes, its source and the log
// it was calibrated from.
func diskAllowance(cfg *DiskGuardConfig) (allowance uint64, source, log string) {
	growth := uint64(cfg.GrowthAllowanceGB) * gib
	limit := uint64(cfg.MaxGrowthAllowanceGB) * gib
	drop, file := calibratedDrop()
	allowance, source = growth, allowanceSourceDefault
	if drop > growth {
		allowance, source, log = drop, allowanceSourceCalibrated, file
	}
	if allowance > limit {
		allowance = limit
		if source == allowanceSourceCalibrated {
			source = allowanceSourceCapped
		} else {
			// The configured growth allowance itself exceeds the cap.
			source = allowanceSourceDefault
		}
	}
	return allowance, source, log
}

// calibratedDrop returns the largest free_before - free_min of the newest
// diskCalibrationRuns run logs (either verb) in applyLogDir() and the file it
// came from. Logs are ordered by the UTC stamp in their names. Only the text
// after the verb's end marker is read; a log with no trailer or no disk: line is
// skipped.
func calibratedDrop() (uint64, string) {
	entries, err := os.ReadDir(applyLogDir())
	if err != nil {
		return 0, ""
	}
	type runLog struct {
		name  string
		stamp time.Time
		kind  logKind
	}
	var logs []runLog
	for _, e := range entries {
		n := e.Name()
		if !e.Type().IsRegular() || !strings.HasSuffix(n, applyLogSuffix) {
			continue
		}
		var kind logKind
		switch {
		case strings.HasPrefix(n, applyLogPrefix):
			kind = applyLogKind
		case strings.HasPrefix(n, buildLogPrefix):
			kind = buildLogKind
		default:
			continue
		}
		rest := strings.TrimPrefix(n, kind.prefix)
		stampStr, _, _ := strings.Cut(rest, "-")
		stamp, err := time.Parse(diskLogTimeLayout, stampStr)
		if err != nil {
			continue
		}
		logs = append(logs, runLog{name: n, stamp: stamp, kind: kind})
	}
	sort.Slice(logs, func(i, j int) bool {
		if !logs[i].stamp.Equal(logs[j].stamp) {
			return logs[i].stamp.After(logs[j].stamp)
		}
		return logs[i].name > logs[j].name
	})
	if len(logs) > diskCalibrationRuns {
		logs = logs[:diskCalibrationRuns]
	}
	var best uint64
	var bestFile string
	for _, l := range logs {
		data, err := os.ReadFile(filepath.Join(applyLogDir(), l.name))
		if err != nil {
			continue
		}
		idx := strings.LastIndex(string(data), l.kind.trailer)
		if idx < 0 {
			continue
		}
		before, min, concurrent, ok := parseDiskLine(string(data)[idx:])
		if !ok || concurrent || min >= before {
			continue
		}
		if d := before - min; d > best {
			best, bestFile = d, l.name
		}
	}
	return best, bestFile
}

// parseDiskLine finds the `disk:` line in a trailer and returns its
// free_before_bytes, free_min_bytes and whether the run was marked concurrent.
func parseDiskLine(trailer string) (before, min uint64, concurrent, ok bool) {
	for _, line := range strings.Split(trailer, "\n") {
		if !strings.HasPrefix(line, diskLogLinePrefix) {
			continue
		}
		var gotB, gotM bool
		for _, f := range strings.Fields(strings.TrimPrefix(line, diskLogLinePrefix)) {
			k, v, found := strings.Cut(f, "=")
			if !found {
				continue
			}
			if k == "concurrent" {
				concurrent = v == "true"
				continue
			}
			n, err := strconv.ParseUint(v, 10, 64)
			if err != nil {
				continue
			}
			switch k {
			case "free_before_bytes":
				before, gotB = n, true
			case "free_min_bytes":
				min, gotM = n, true
			}
		}
		return before, min, concurrent, gotB && gotM
	}
	return 0, 0, false, false
}

// checkDiskHeadroom is the pinned verb-specific disk_headroom step. It ALWAYS
// records the step; it measures only when the guard is enabled and not off.
// noRefuse is build's "apply would skip this run" case: measure and record
// skipped_unchanged, never refuse.
func (ws *Workspace) checkDiskHeadroom(ctx context.Context, out io.Writer, verb string, p *rebuildPlan, noRefuse bool) error {
	ws.recordStep(verb, false, stepDiskHeadroom)
	g := ws.diskGuard
	if g == nil {
		return nil
	}
	if g.Mode == DiskGuardOff {
		p.disk = &diskRun{verdict: verdictOff}
		return nil
	}
	path := ws.storeDir()
	free, err := g.FreeBytes(path)
	if err != nil {
		fmt.Fprintf(out, "warning: could not measure free space on %s (%v); not checking disk headroom\n", path, err)
		p.disk = &diskRun{verdict: verdictUnknown}
		return nil
	}
	allowance, source, srcLog := diskAllowance(g)
	floor := uint64(g.FloorGB) * gib
	// Each other live rebuild (any root) will grow the store too, and is not
	// serialized with this one: reserve one more allowance per such holder.
	others := liveRebuildHolders()
	required := floor + allowance*uint64(1+others) //nolint:gosec // others is a small non-negative count
	d := &diskRun{
		verdict: verdictOK, source: source, required: required, measured: true,
		before: free, min: free, after: free, freeBytes: g.FreeBytes, storePath: path,
		concurrent: others > 0, liveOthers: liveRebuildHolders,
	}
	p.disk = d
	switch {
	case noRefuse:
		d.verdict = verdictSkippedUnchanged
	case free < required:
		e := &DiskHeadroomError{
			Verb: verb, Free: free, Required: required, Floor: floor, Allowance: allowance * uint64(1+others), Concurrent: others, //nolint:gosec // small count

			Cap: uint64(g.MaxGrowthAllowanceGB) * gib, AllowanceSource: source, SourceLog: srcLog, Remedy: g.Remedy,
		}
		switch {
		case g.Mode == DiskGuardWarn:
			d.verdict = verdictWarned
			fmt.Fprintf(out, "warning: %s\n", strings.Replace(e.Error(), "refused (exit 73)", "would be refused (exit 73; guard mode is warn)", 1))
		case p.opts.AllowLowDisk && g.Confirm != nil && g.Confirm(e):
			d.verdict = verdictOverridden
		default:
			emitRebuildRefused(e)
			p.disk = nil
			return e
		}
	}
	return nil
}

// emitRebuildRefused persists a refusal (which has no run log) to events.jsonl.
// Best effort.
func emitRebuildRefused(e *DiskHeadroomError) {
	lw, err := eventlog.New(eventlog.DefaultPath())
	if err != nil {
		return
	}
	defer func() { _ = lw.Close() }()
	_ = lw.Emit("warn", "rebuild_refused", "pn workspace "+e.Verb+" refused: not enough disk headroom", map[string]any{
		"verb":             e.Verb,
		"free_bytes":       e.Free,
		"required_bytes":   e.Required,
		"allowance_source": e.AllowanceSource,
		"source_log":       e.SourceLog,
	})
}
