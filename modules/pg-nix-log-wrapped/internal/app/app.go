// Package app is the wrapper's control flow: parse flags, decide whether to
// observe at all, run CMD with a json-log-path injected, tail that log into
// OpenTelemetry, and exit with CMD's own status.
//
// Design (Proxy + Observer + Adapter): the wrapper is a process-level Proxy
// for CMD. It never touches CMD's stdio. A tailer goroutine (Observer) feeds
// the nixlog state machine, whose finished activities the recorder (Adapter)
// turns into spans and delta metrics. Every failure before CMD starts falls
// back to exec'ing CMD unmodified and silently (W-2), so telemetry can never
// change what a command does. The one deliberate exception is the unmatched
// --override-input guard (overrideguard.go): a would-be exit 0 becomes
// ExitUnmatchedOverride when nix only warned that an override matched no input.
package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/config"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/logdir"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/nixlog"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/recorder"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/resolve"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/retain"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/tailer"
	"github.com/phillipgreenii/x/otelsetup"
	"github.com/phillipgreenii/x/otelsetup/spool"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/metric"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"
)

const (
	// ServiceName is set in code, never from OTEL_SERVICE_NAME.
	ServiceName = "pg-nix-log-wrapped"
	// SpanQueueSize is the span batch queue (W-8), far above the SDK's 2048.
	SpanQueueSize = 16384
	// DefaultFlushTimeout bounds the end-of-run export (W-9 e).
	DefaultFlushTimeout = 2 * time.Second
	// ErrTypeNonzeroExit is the invocation's error.type when nothing more
	// specific than the exit code is known.
	ErrTypeNonzeroExit = "nonzero_exit"
	// drainFor bounds the tailer's final drain after CMD exits.
	drainFor = 2 * time.Second
)

// Telemetry is the slice of an OTel setup the wrapper needs. The default
// comes from otelsetup.Init; tests inject in-memory providers.
type Telemetry struct {
	Tracer   trace.Tracer
	Meter    metric.Meter
	Shutdown func(context.Context) error
}

// Deps is everything Run touches in the outside world.
type Deps struct {
	Args []string // without argv[0]
	// Argv0 is os.Args[0]. A base name of nix or darwin-rebuild selects shim
	// mode (RunShim); any other value, including empty, is the wrapper proper.
	Argv0   string
	Environ []string
	Euid    int
	Pid     int
	Home    string
	// Executable is the wrapper's own path, used to skip itself on PATH.
	Executable string
	Version    string

	Stdout, Stderr io.Writer
	// Child stdio is inherited from these (the real process streams).
	ChildStdin  io.Reader
	ChildStdout io.Writer
	ChildStderr io.Writer

	Now func() time.Time
	// Exec replaces the process (fail-open path). It returns only on failure.
	Exec         func(path string, argv, env []string) error
	NewTelemetry func(ctx context.Context, cfg otelsetup.Config, opts ...otelsetup.Option) (Telemetry, error)
	ReadFile     func(string) ([]byte, error)
	// SpoolOwner reports the uid owning a file, for the root spool ownership
	// check; nil selects the real one (tests inject a fake instead of chown).
	SpoolOwner func(os.FileInfo) (uid int, ok bool)
	// RootSpoolDir overrides config.DefaultRootSpoolDir (tests only).
	RootSpoolDir string

	// RootConfigPath and StorePrefix locate and vouch for the root shim
	// configuration (shimconfig.go). Empty selects the production defaults;
	// tests inject temporary ones because they cannot write under /nix/store.
	RootConfigPath string
	StorePrefix    string

	// RootLogDir overrides logdir.RootDir (tests only).
	RootLogDir string
	// LogSizeCap overrides the W-12 PARSE cap (counted in retained bytes, not
	// raw file offset); zero selects the default.
	LogSizeCap int64
	// RetainedCap overrides the retained-file cap (writing .jsonl stops when
	// hit; parsing continues); zero selects retain.DefaultCap.
	RetainedCap int64
	// Sweep limits override the W-10 defaults when non-zero.
	SweepMaxAge   time.Duration
	SweepTotalCap int64
	PollInterval  time.Duration
	FlushTimeout  time.Duration
}

// DefaultDeps wires the real process environment.
func DefaultDeps(version string) Deps {
	exe, _ := os.Executable()
	home, _ := os.UserHomeDir()
	return Deps{
		Args:           os.Args[1:],
		Argv0:          os.Args[0],
		RootConfigPath: DefaultRootConfigPath,
		StorePrefix:    DefaultStorePrefix,
		Environ:        os.Environ(),
		Euid:           os.Geteuid(),
		Pid:            os.Getpid(),
		Home:           home,
		Executable:     exe,
		Version:        version,
		Stdout:         os.Stdout,
		Stderr:         os.Stderr,
		ChildStdin:     os.Stdin,
		ChildStdout:    os.Stdout,
		ChildStderr:    os.Stderr,
		Now:            time.Now,
		Exec:           syscall.Exec,
		NewTelemetry: func(ctx context.Context, cfg otelsetup.Config, opts ...otelsetup.Option) (Telemetry, error) {
			t, err := otelsetup.Init(ctx, cfg, opts...)
			if err != nil {
				return Telemetry{}, err
			}
			return Telemetry{Tracer: t.Tracer, Meter: t.Meter, Shutdown: t.Shutdown}, nil
		},
		ReadFile:   os.ReadFile,
		SpoolOwner: fileOwner,
	}
}

type runner struct {
	Deps
	getenv func(string) string
	// startedBy is the nix.started_by span attribute value.
	startedBy string
}

// Values of the nix.started_by span attribute (a closed set).
const (
	StartedByShim     = "shim"
	StartedByPn       = "pn"
	StartedByExplicit = "explicit"
	// StartedByEnv is set to "pn" by pn's explicit wrapper decorator; any other
	// value reads as explicit.
	StartedByEnv = "PG_NIX_LOG_STARTED_BY"
	// ActiveEnv is the nesting guard exported into CMD's environment when the
	// wrapper wraps a run. Only shim mode honours it.
	ActiveEnv = "PG_NIX_LOG_ACTIVE"
)

func (r *runner) debugf(format string, args ...any) {
	if r.getenv("PG_NIX_LOG_DEBUG") == "1" {
		fmt.Fprintf(r.Stderr, "pg-nix-log-wrapped: "+format+"\n", args...)
	}
}

// Run executes the wrapper and returns the process exit code. It returns only
// on the observed path; the fail-open path replaces the process via Deps.Exec.
func Run(d Deps) int {
	if tool, ok := shimName(d.Argv0); ok {
		return RunShim(d, tool)
	}
	// The OTel SDK reports export errors through a global handler that logs
	// to stderr by default. The wrapper MUST be silent on stderr (W-2).
	log.SetOutput(io.Discard)
	r := &runner{Deps: d, getenv: envLookup(d.Environ), startedBy: StartedByExplicit}
	if r.getenv(StartedByEnv) == StartedByPn {
		r.startedBy = StartedByPn
	}
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) { r.debugf("otel: %v", err) }))

	opts, err := config.ParseArgs(d.Args)
	if err != nil {
		fmt.Fprintf(d.Stderr, "pg-nix-log-wrapped: %v\n\n%s", err, config.Usage)
		return 2
	}
	if opts.Help {
		fmt.Fprint(d.Stdout, config.Usage)
		return 0
	}
	if opts.Check {
		return r.check(opts)
	}
	if len(opts.Cmd) == 0 {
		fmt.Fprint(d.Stderr, "pg-nix-log-wrapped: no command given\n\n"+config.Usage)
		return 2
	}

	var self os.FileInfo
	if d.Executable != "" {
		self, _ = os.Stat(d.Executable)
	}
	cmdPath, err := resolve.LookPath(opts.Cmd[0], r.getenv("PATH"), self)
	if err != nil {
		fmt.Fprintln(d.Stderr, err)
		var perm *resolve.PermissionError
		if errors.As(err, &perm) {
			return 126
		}
		return 127
	}
	return r.observe(opts, cmdPath)
}

// observe is the part of a run after CMD is resolved: decide whether to
// observe at all, and either run CMD observed or exec it unmodified.
func (r *runner) observe(opts config.Options, cmdPath string) int {
	d := r.Deps
	passthrough := func(why string) int {
		r.debugf("fail open: %s", why)
		err := d.Exec(cmdPath, opts.Cmd, d.Environ)
		if err == nil {
			return 0 // only a test double returns nil; the real Exec never returns on success
		}
		fmt.Fprintf(d.Stderr, "fork/exec %s: %v\n", cmdPath, err)
		return 126
	}

	if off, why := config.Disabled(r.getenv); off {
		return passthrough(why)
	}
	res := config.Resolve(config.Inputs{Opts: opts, Getenv: r.getenv, Euid: d.Euid, Home: d.Home, ReadFile: d.ReadFile, RootSpoolDir: d.RootSpoolDir})
	// A run carrying --override-input is still observed (without export) when
	// telemetry is off, so the unmatched-override guard can see nix's warning.
	// Every other run keeps the exact passthrough it always had.
	guarded := func(why string) int {
		if newOverrideGuard(opts.Cmd, r.getenv) != nil {
			if s, err := r.setupGuardOnly(opts, cmdPath); err == nil {
				r.debugf("telemetry off (%s); observing for the override guard only", why)
				return s.run()
			}
		}
		return passthrough(why)
	}
	if res.SpoolDir == "" {
		if res.Off != "" {
			return guarded(res.Off)
		}
		return guarded("no spool directory resolved")
	}

	s, err := r.setup(opts, res, cmdPath)
	if err != nil {
		return guarded(err.Error())
	}
	return s.run()
}

func envLookup(environ []string) func(string) string {
	return func(key string) string {
		for _, kv := range environ {
			if k, v, ok := strings.Cut(kv, "="); ok && k == key {
				return v
			}
		}
		return ""
	}
}

// session is everything set up before CMD starts.
type session struct {
	r       *runner
	opts    config.Options
	cmdPath string
	env     []string

	// files is the run's scratch/retained pair: nix writes files.RawPath, the
	// wrapper writes the filtered copy to files.OutPath. logPath is the
	// RETAINED path (nix.log.file), never the scratch one.
	files   *logdir.Files
	logPath string
	retain  *retain.Handler
	// retainedTruncated is set by closeLogs: the retained cap was hit.
	retainedTruncated bool
	tel               Telemetry
	inv               trace.Span
	rec               *recorder.Recorder
	proc              *nixlog.Processor
	tail              *tailer.Tailer
	guard             *overrideGuard // nil unless CMD carries --override-input
	start             time.Time
}

func (r *runner) flushTimeout() time.Duration {
	if v := r.getenv("PG_NIX_LOG_FLUSH_TIMEOUT"); v != "" {
		if d, err := time.ParseDuration(v); err == nil && d > 0 {
			return d
		}
	}
	if r.FlushTimeout > 0 {
		return r.FlushTimeout
	}
	return DefaultFlushTimeout
}

// setup prepares the log file and telemetry. Any error (or panic) means CMD
// has not started and the caller should fail open.
func (r *runner) setup(opts config.Options, res config.Resolved, cmdPath string) (s *session, err error) {
	defer func() {
		if p := recover(); p != nil {
			s, err = nil, fmt.Errorf("setup panic: %v", p)
		}
	}()

	if res.Root {
		// Before anything is created: a symlink or a directory another uid
		// owns at the root spool path makes root fail open.
		owner := r.SpoolOwner
		if owner == nil {
			owner = fileOwner
		}
		if err := logdir.PrepareRootSpool(res.SpoolDir, owner); err != nil {
			return nil, err
		}
	}
	dir, err := logdir.Select(logdir.Params{
		Euid: r.Euid, Flag: opts.LogDir, XDGState: r.getenv("XDG_STATE_HOME"),
		Home: r.Home, RootDir: r.RootLogDir,
	})
	if err != nil {
		return nil, err
	}
	if err := logdir.Prepare(dir, r.Euid); err != nil {
		return nil, err
	}
	maxAge, totalCap := logdir.DefaultMaxAge, logdir.DefaultTotalCap
	if r.SweepMaxAge > 0 {
		maxAge = r.SweepMaxAge
	}
	if r.SweepTotalCap > 0 {
		totalCap = r.SweepTotalCap
	}
	logdir.SweepWith(dir, r.Now(), maxAge, totalCap, logdir.SweepOptions{RetainedCap: r.RetainedCap})
	files, err := logdir.Create(dir, r.Now(), r.Pid)
	if err != nil {
		return nil, err
	}
	logPath := files.OutPath
	fail := func(err error) (*session, error) {
		files.Remove()
		return nil, err
	}
	if strings.ContainsAny(files.RawPath, "\r\n") {
		return fail(errors.New("log path contains a newline"))
	}

	ctx := context.Background()
	if tp := res.Traceparent; tp != "" {
		// A malformed traceparent yields no span context: a fresh root trace.
		ctx = propagation.TraceContext{}.Extract(ctx, propagation.MapCarrier{"traceparent": tp})
	}
	role := spool.RoleUser
	if res.Root {
		role = spool.RoleRoot
	}
	// The wrapper is silent on spool failure: write errors reach the debug
	// output only (PG_NIX_LOG_DEBUG=1).
	tel, err := r.NewTelemetry(ctx, otelsetup.Config{
		SpoolDir: res.SpoolDir, SpoolRole: role, ServiceName: ServiceName, Version: r.Version,
	}, otelsetup.WithSpanQueueSize(SpanQueueSize), otelsetup.WithTimeout(r.flushTimeout()),
		otelsetup.WithOnError(func(err error) { r.debugf("otel-spool: %v", err) }))
	if err != nil {
		return fail(err)
	}

	start := r.Now()
	subcommand := Subcommand(opts.Cmd)
	ctx, inv := tel.Tracer.Start(ctx, "nix.invocation",
		trace.WithSpanKind(trace.SpanKindInternal), trace.WithTimestamp(start),
		trace.WithAttributes(
			attribute.String("command", filepath.Base(opts.Cmd[0])),
			attribute.String("nix.subcommand", subcommand),
			attribute.String("nix.log.file", logPath),
			attribute.String("nix.started_by", r.startedBy),
		))
	rec, err := recorder.New(ctx, tel.Tracer, tel.Meter)
	if err != nil {
		inv.End(trace.WithTimestamp(r.Now()))
		return fail(err)
	}
	proc := nixlog.NewProcessor(rec, nixlog.Options{MinSubstituteSpan: opts.MinSubstituteSpan})
	var next retain.Observer = proc
	guard := newOverrideGuard(opts.Cmd, r.getenv)
	if guard != nil {
		guard.next = proc
		next = guard
	}
	// tailer -> retain.Handler (writes the filtered copy, reports retained
	// bytes) -> guard -> processor. Every line reaches the processor.
	ret := &retain.Handler{W: retain.NewWriter(files.Out, r.RetainedCap), Next: next}
	return &session{
		r: r, opts: opts, cmdPath: cmdPath,
		// nix writes the scratch file; nix.log.file names the retained one.
		env:   withActive(ChildEnv(r.Environ, files.RawPath)),
		files: files, logPath: logPath, retain: ret, tel: tel, inv: inv, rec: rec, proc: proc,
		tail:  tailer.New(files.Raw, ret, r.Now, r.LogSizeCap),
		guard: guard,
		start: start,
	}, nil
}

// ChildEnv returns environ with "json-log-path = <logPath>" (the scratch .raw
// file; the wrapper filters it into the retained .jsonl) appended to any
// ambient NIX_CONFIG (W-5). A later json-log-path line wins in nix, so no
// argument rewriting is needed.
func ChildEnv(environ []string, logPath string) []string {
	ambient, seen := "", false
	out := make([]string, 0, len(environ)+1)
	for _, kv := range environ {
		if v, ok := strings.CutPrefix(kv, "NIX_CONFIG="); ok {
			if !seen {
				ambient, seen = v, true
			}
			continue
		}
		out = append(out, kv)
	}
	if ambient != "" && !strings.HasSuffix(ambient, "\n") {
		ambient += "\n"
	}
	return append(out, "NIX_CONFIG="+ambient+"json-log-path = "+logPath)
}

// withActive sets the nesting guard in env, replacing any earlier value. It is
// applied only to the environment of a WRAPPED run; the fail-open exec keeps
// the caller's environment untouched.
func withActive(env []string) []string {
	out := make([]string, 0, len(env)+1)
	for _, kv := range env {
		if !strings.HasPrefix(kv, ActiveEnv+"=") {
			out = append(out, kv)
		}
	}
	return append(out, ActiveEnv+"=1")
}

// run is the observed path: start CMD, tail, finish in the W-9 order.
func (s *session) run() int {
	r := s.r
	cmd := exec.CommandContext(context.Background(), s.cmdPath)
	cmd.Args = s.opts.Cmd
	cmd.Env = s.env
	cmd.Stdin, cmd.Stdout, cmd.Stderr = r.ChildStdin, r.ChildStdout, r.ChildStderr

	// SIGINT is caught (never ignored: an ignored disposition would be
	// inherited by CMD) and deliberately not forwarded: a terminal Ctrl-C
	// already reaches CMD through the shared process group.
	sigs := make(chan os.Signal, 8)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGINT)
	endSignals := func() { signal.Stop(sigs); close(sigs) }

	stop := make(chan struct{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer func() { _ = recover() }() // a tailer bug MUST NOT touch CMD
		s.tail.Run(stop, r.PollInterval, drainFor)
	}()

	if err := cmd.Start(); err != nil {
		endSignals()
		close(stop)
		<-done
		s.abandon()
		fmt.Fprintf(r.Stderr, "%v\n", err)
		if errors.Is(err, fs.ErrNotExist) {
			return 127
		}
		return 126
	}
	go func() {
		for sig := range sigs {
			if sig == syscall.SIGINT {
				continue
			}
			_ = cmd.Process.Signal(sig)
		}
	}()

	werr := cmd.Wait()
	endSignals()
	code := exitCode(cmd.ProcessState, werr)
	close(stop) // (b) drain the file to EOF
	<-done
	s.closeLogs() // the .jsonl is complete: drop the scratch file
	// Unmatched-override guard: only a would-be exit 0 is converted.
	if code == 0 && len(s.guard.unmatched()) > 0 {
		s.guard.report(r.Stderr)
		code = ExitUnmatchedOverride
	}
	s.finish(code)
	return code
}

// abandon releases everything when CMD never started.
func (s *session) abandon() {
	s.inv.End(trace.WithTimestamp(s.r.Now()))
	s.files.Remove()
	s.shutdown()
}

// closeLogs completes the retained log and then deletes the scratch file:
// flush and close the .jsonl first, and keep the .raw if that fails (the next
// sweep finalizes it once this pid is gone). It runs after the tailer has
// drained, on the normal exit path and on forwarded signals alike (a signal
// only ends CMD earlier). Never panics out: it must not affect the exit code.
func (s *session) closeLogs() {
	defer func() { _ = recover() }()
	s.retainedTruncated = s.retain.W.Truncated()
	ferr := s.retain.W.Flush()
	cerr := s.files.Out.Close()
	_ = s.files.Raw.Close()
	if ferr == nil && cerr == nil {
		_ = os.Remove(s.files.RawPath)
	}
}

func (s *session) shutdown() {
	ctx, cancel := context.WithTimeout(context.Background(), s.r.flushTimeout()+500*time.Millisecond)
	defer cancel()
	if err := s.tel.Shutdown(ctx); err != nil {
		s.r.debugf("telemetry shutdown: %v", err)
	}
}

// finish performs W-9 (c) to (e); (a), (b) and (f) belong to run.
func (s *session) finish(code int) {
	defer func() {
		if p := recover(); p != nil {
			s.r.debugf("finish panic: %v", p)
		}
	}()
	end := s.r.Now()
	s.proc.Finish(end) // (c) close open activities with error status
	sum := s.proc.Summary()
	s.inv.SetAttributes(
		attribute.Int("process.exit.code", code),
		attribute.Float64("nix.tailer.lag", s.tail.MaxLag().Seconds()),
		attribute.Int("nix.plan.build", sum.PlanBuild),
		attribute.Int("nix.plan.fetch", sum.PlanFetch),
	)
	// Aggregate progress: what nix scheduled and finished, summed over the
	// run's aggregate activities. Span attributes only, never metric labels.
	if sum.HasBuilds {
		s.inv.SetAttributes(
			attribute.Int64("nix.builds.done", sum.Builds.Done),
			attribute.Int64("nix.builds.expected", sum.Builds.Expected),
			attribute.Int64("nix.builds.failed", sum.Builds.Failed),
		)
	}
	if sum.HasFetch {
		s.inv.SetAttributes(
			attribute.Int64("nix.fetch.done", sum.Fetch.Done),
			attribute.Int64("nix.fetch.expected", sum.Fetch.Expected),
		)
	}
	// Failure diagnostics (pg2-sdbhh4.4). nix.error.message and nix.failed.drvs
	// are free text: span attributes only, NEVER metric labels.
	if sum.FirstError != "" {
		s.inv.SetAttributes(attribute.String("nix.error.message", sum.FirstError))
	}
	if len(sum.FailedDrvs) > 0 {
		s.inv.SetAttributes(attribute.StringSlice("nix.failed.drvs", sum.FailedDrvs))
	}
	if sum.EvalCacheBusy > 0 {
		s.inv.SetAttributes(attribute.Int("nix.ignored.eval_cache_busy", sum.EvalCacheBusy))
	}
	if sum.DBBusy > 0 {
		s.inv.SetAttributes(attribute.Int("nix.db_busy", sum.DBBusy))
	}
	if sum.Waits > 0 {
		s.inv.SetAttributes(attribute.Int("nix.build.wait.count", sum.Waits))
	}
	evalDur, evalOnly := EvalDuration(s.start, end, sum)
	s.inv.SetAttributes(attribute.Float64("nix.eval.duration", evalDur.Seconds()))
	if evalOnly {
		s.inv.SetAttributes(attribute.Bool("nix.eval.only", true))
	}
	if s.tail.Truncated() {
		s.inv.SetAttributes(attribute.Bool("nix.log.truncated", true))
	}
	if s.retainedTruncated {
		s.inv.SetAttributes(attribute.Bool("nix.log.retained.truncated", true))
	}
	kind := ""
	if code != 0 {
		// error.type is the closed set nixlog.FailureKinds, or the generic
		// nonzero_exit when nothing more specific is known.
		kind = sum.FailureKind(code)
		errType := kind
		if errType == "" {
			errType = ErrTypeNonzeroExit
		}
		s.inv.SetAttributes(attribute.String("error.type", errType))
		s.inv.SetStatus(codes.Error, fmt.Sprintf("exit code %d", code))
	}
	s.inv.End(trace.WithTimestamp(end)) // (d)
	s.rec.Invocation(filepath.Base(s.opts.Cmd[0]), Subcommand(s.opts.Cmd), end.Sub(s.start), code != 0, kind)
	s.shutdown() // (e) bounded flush
}

// EvalDuration is the time from the invocation start to the first activity
// whose type is not 0 (the first build, fetch or other non-evaluation work),
// from the read-time stamp of that line. When no such activity ever occurred
// (everything was cached) it is the whole invocation and evalOnly is true.
// A stamp before start (clock step) is clamped to zero.
func EvalDuration(start, end time.Time, sum nixlog.Summary) (d time.Duration, evalOnly bool) {
	if !sum.HasFirstActive {
		return end.Sub(start), true
	}
	return max(sum.FirstActive.Sub(start), 0), false
}

// exitCode maps a finished process to a shell-style code: the exit status, or
// 128+n when it died of signal n (Go's ExitCode() is -1 then).
func exitCode(ps *os.ProcessState, waitErr error) int {
	if ps == nil {
		_ = waitErr
		return 126
	}
	if ws, ok := ps.Sys().(syscall.WaitStatus); ok {
		if ws.Signaled() {
			return 128 + int(ws.Signal())
		}
		return ws.ExitStatus()
	}
	return ps.ExitCode()
}

// check implements --check (W-11): print the resolved spool directory, whether
// it is writable and how many files wait in it, and whether the log directory
// is writable, then the shim lines (shimcheck.go) and a final status line. Exit
// 0 only when telemetry would actually run AND both nix and darwin-rebuild
// resolve to a shim.
func (r *runner) check(opts config.Options) int {
	healthy := true
	if off, why := config.Disabled(r.getenv); off {
		fmt.Fprintf(r.Stdout, "telemetry: disabled (%s)\n", why)
		healthy = false
	}
	// The shim opts a root run into the root spool from the root configuration
	// (shim.go); a direct root --check has no such flag, so judge the same
	// resolution the shim would make.
	if r.Euid == 0 && !opts.RootSpool {
		if rc, why := r.loadRootConfig(); why == "" && rc.RootSpool {
			opts.RootSpool = true
		}
	}
	res := config.Resolve(config.Inputs{Opts: opts, Getenv: r.getenv, Euid: r.Euid, Home: r.Home, ReadFile: r.ReadFile, RootSpoolDir: r.RootSpoolDir})
	if res.Off != "" {
		fmt.Fprintf(r.Stdout, "telemetry: disabled (%s)\n", res.Off)
		healthy = false
	} else if res.SpoolDir == "" {
		fmt.Fprintln(r.Stdout, "spool-dir: none resolved (telemetry is off)")
		healthy = false
	} else if !r.checkSpool(res) {
		healthy = false
	}
	dir, err := logdir.Select(logdir.Params{
		Euid: r.Euid, Flag: opts.LogDir, XDGState: r.getenv("XDG_STATE_HOME"),
		Home: r.Home, RootDir: r.RootLogDir,
	})
	if err == nil {
		err = writable(dir, r.Euid)
	}
	if err != nil {
		fmt.Fprintf(r.Stdout, "log-dir: %s (writable: no: %v)\n", dir, err)
		healthy = false
	} else {
		fmt.Fprintf(r.Stdout, "log-dir: %s (writable: yes)\n", dir)
	}
	shimOK := r.checkShim()
	fmt.Fprintf(r.Stdout, StatusPrefix+"telemetry=%s shim=%s\n", okWord(healthy), okWord(shimOK))
	if healthy && shimOK {
		return 0
	}
	return 1
}

func writable(dir string, euid int) error {
	if err := logdir.Prepare(dir, euid); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".check-*")
	if err != nil {
		return err
	}
	name := f.Name()
	_ = f.Close()
	return os.Remove(name)
}
