// Package telemetry is pn's OpenTelemetry facade (ADR 0028).
//
// It wraps the shared phillipgreenii/x/otelsetup package with pn's own span
// vocabulary:
//
//	pn.verb  (root, one per pn invocation)
//	  pn.hook  (one per fired pre/post hook event)
//	    pn.exec  (the hook's subprocesses)
//	  pn.repo  (one per repo a workspace verb touches)
//	    pn.relock  (one per relock of a repo's flake inputs; kind siblings or flake)
//	    pn.ul.step  (one per UL_STEP line update-locks.sh printed; name and outcome)
//	    pn.exec  (one per subprocess, emitted by the exec.Runner decorator)
//
// The pn.verb span of `workspace update` carries pn.update.scope (siblings,
// flake or full).
//
// and the pn.command.duration histogram (seconds), recorded once per
// invocation when the root span ends.
//
// Design notes:
//   - Null Object: with no OTLP endpoint resolved, New returns a working
//     Telemetry backed by no-op providers. No exporter is built, no network
//     call is made, no goroutine is started and no file is created, so every
//     call site can use the API unconditionally.
//   - The Telemetry travels in the context.Context (WithTelemetry / From);
//     library code that has no Telemetry in its context still works (no-op).
//   - Shutdown is idempotent and bounded: a flush failure is returned to the
//     caller but MUST NOT change pn's exit code (cli.Execute ignores it).
//   - WHETHER and WHERE to export is decided elsewhere, by telemetrycfg
//     (flag > env > telemetry.toml, plus the force-off controls); this package
//     only turns the resolved endpoint into exporters.
package telemetry

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/phillipgreenii/x/otelsetup"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/metric"
	metricnoop "go.opentelemetry.io/otel/metric/noop"
	"go.opentelemetry.io/otel/trace"
	tracenoop "go.opentelemetry.io/otel/trace/noop"
)

const (
	// ServiceName is the service.name resource attribute. It is set in code,
	// never taken from OTEL_SERVICE_NAME.
	ServiceName = "pn"

	// ShutdownTimeout bounds the final flush so a down collector can never
	// hang pn on exit.
	ShutdownTimeout = 3 * time.Second

	// Span and metric names. Metric names MUST exist in otelsetup's
	// generated metrics.json catalog.
	SpanVerb              = "pn.verb"
	SpanRepo              = "pn.repo"
	SpanExec              = "pn.exec"
	SpanHook              = "pn.hook"
	SpanRelock            = "pn.relock"
	SpanULStep            = "pn.ul.step"
	MetricCommandDuration = "pn.command.duration"
	MetricPlanBuilds      = "pn.plan.builds"
	MetricEvalDuration    = "pn.eval.duration"
)

// Attribute keys.
const (
	AttrVerb = "pn.verb"
	// AttrRelockKind is the kind of a pn.relock span ("siblings" or "flake");
	// AttrRelockChanged is how many flake inputs the relock moved.
	AttrRelockKind = "pn.relock.kind"
	// AttrUpdateScope is the --scope of a workspace update, set on pn.verb.
	AttrUpdateScope   = "pn.update.scope"
	AttrRelockChanged = "pn.relock.changed"
	// AttrULStepName and AttrULStepOutcome describe a pn.ul.step span: the
	// update-locks.sh step and how it ended (ok, skipped, deferred, transient,
	// failed or aborted).
	AttrULStepName    = "pn.ul.step.name"
	AttrULStepOutcome = "pn.ul.step.outcome"
	AttrRepo          = "pn.repo"
	AttrStatus        = "status"
	AttrExitCode      = "process.exit.code"
	AttrErrorType     = "error.type"
	AttrExecutable    = "process.executable.name"
	// AttrToolNotFound marks a pn.exec span that records a refused launch: the
	// command was on neither PATH nor the system profile, so no process ran.
	AttrToolNotFound = "pn.exec.tool_not_found"
	// AttrExecSubcommand is the closed-allowlist subcommand of a pn.exec span
	// (exec.ExecSubcommand), e.g. "darwin-rebuild switch" or "other".
	AttrExecSubcommand = "pn.exec.subcommand"
	// AttrExecWrapped and AttrExecWrapSkipReason record, on a pn.exec span of a
	// call that asked to run under pg-nix-log-wrapped (RunOptions.WrapNix),
	// whether it did and, when not, why.
	AttrExecWrapped        = "pn.exec.wrapped"
	AttrExecWrapSkipReason = "pn.exec.wrap_skip_reason"
	// AttrProcessSignal is the signal that ended a pn.exec or pn.verb span
	// (with error.type=signal), e.g. "SIGINT".
	AttrProcessSignal = "process.signal"
	ErrorTypeSignal   = "signal"
	StatusOK          = "ok"
	StatusError       = "error"

	// Build-plan attributes on the pn.repo span (bead pg2-sdbhh4.10); names are
	// aligned with the wrapper's nix.plan.build / nix.plan.fetch.
	AttrPlanBuild       = "pn.plan.build"
	AttrPlanFetch       = "pn.plan.fetch"
	AttrPlanDownloadMiB = "pn.plan.download_mib"

	// Disk-headroom attributes on the pn.repo span of build and apply: what the
	// disk guard measured and decided (free space before, minimum during, after,
	// the required figure, where the allowance came from, the verdict).
	AttrDiskFreeBefore      = "pn.disk.free_before_bytes"
	AttrDiskFreeMin         = "pn.disk.free_min_bytes"
	AttrDiskFreeAfter       = "pn.disk.free_after_bytes"
	AttrDiskRequired        = "pn.disk.required_bytes"
	AttrDiskAllowanceSource = "pn.disk.allowance_source"
	AttrDiskVerdict         = "pn.disk.verdict"

	// Rebuild-context attributes on the pn.repo span of build and apply (bead
	// pg2-sdbhh4.13). pn.verb is not reachable from workspace code, so they live
	// on pn.repo.
	AttrTerminal           = "pn.terminal"
	AttrHostname           = "pn.hostname"
	AttrBuilder            = "pn.builder"
	AttrOverrideCount      = "pn.override.count"
	AttrApplyForce         = "pn.apply.force"
	AttrApplyRebuild       = "pn.apply.rebuild"
	AttrApplyRebuildReason = "pn.apply.rebuild_reason"

	// pn.hook span attributes.
	AttrHookWhen = "pn.hook.when"
	AttrHookName = "pn.hook.name"
)

// Telemetry is the process-wide telemetry handle.
type Telemetry struct {
	tracer          trace.Tracer
	commandDuration metric.Float64Histogram
	planBuilds      metric.Int64Histogram
	evalDuration    metric.Float64Histogram
	enabled         bool

	shutdown func(context.Context) error
	timeout  time.Duration

	once    sync.Once
	downErr error
	calls   int // number of Shutdown bodies actually executed (test seam)
	mu      sync.Mutex
}

// New builds telemetry that writes OTLP files to spoolDir (telemetrycfg.Resolution.SpoolDir,
// an absolute directory). An empty spoolDir yields the no-op Telemetry. Callers
// SHOULD pass otelsetup.WithOnError to learn of spool write failures. On an Init error the no-op Telemetry is returned together with
// the error so callers may log it and carry on (telemetry must never stop pn).
func New(ctx context.Context, version, spoolDir string, opts ...otelsetup.Option) (*Telemetry, error) {
	return NewWithShutdownTimeout(ctx, version, spoolDir, ShutdownTimeout, opts...)
}

// NewWithShutdownTimeout is New with an explicit bound on the final flush. Production
// code uses New (ShutdownTimeout); tests inject a short bound so they need not wait
// out the real one.
func NewWithShutdownTimeout(ctx context.Context, version, spoolDir string, timeout time.Duration, opts ...otelsetup.Option) (*Telemetry, error) {
	opts = append([]otelsetup.Option{otelsetup.WithTimeout(timeout)}, opts...)
	ot, err := otelsetup.Init(ctx, otelsetup.Config{
		SpoolDir:    spoolDir,
		ServiceName: ServiceName,
		Version:     version,
	}, opts...)
	if err != nil {
		return Disabled(), err
	}
	t := &Telemetry{enabled: ot.Enabled(), timeout: timeout}
	t.tracer = ot.Tracer
	t.commandDuration = mustHistogram(ot.Meter)
	t.planBuilds = mustPlanBuilds(ot.Meter)
	t.evalDuration = mustEvalDuration(ot.Meter)
	t.shutdown = ot.Shutdown
	return t, nil
}

// Disabled returns the no-op Telemetry.
func Disabled() *Telemetry {
	return &Telemetry{
		tracer:          tracenoop.NewTracerProvider().Tracer(ServiceName),
		commandDuration: mustHistogram(metricnoop.NewMeterProvider().Meter(ServiceName)),
		planBuilds:      mustPlanBuilds(metricnoop.NewMeterProvider().Meter(ServiceName)),
		evalDuration:    mustEvalDuration(metricnoop.NewMeterProvider().Meter(ServiceName)),
	}
}

// NewWithProviders builds an enabled Telemetry from caller-supplied providers
// (in-memory exporters in tests). shutdown may be nil.
func NewWithProviders(tracer trace.Tracer, meter metric.Meter, shutdown func(context.Context) error) *Telemetry {
	return &Telemetry{
		tracer:          tracer,
		commandDuration: mustHistogram(meter),
		planBuilds:      mustPlanBuilds(meter),
		evalDuration:    mustEvalDuration(meter),
		enabled:         true,
		shutdown:        shutdown,
		timeout:         ShutdownTimeout,
	}
}

func mustHistogram(m metric.Meter) metric.Float64Histogram {
	h, err := m.Float64Histogram(
		MetricCommandDuration,
		metric.WithUnit("s"),
		metric.WithDescription("Wall-clock duration of one pn invocation, by verb and status."),
	)
	if err != nil {
		// Only possible for an invalid instrument name; ours is constant.
		h, _ = metricnoop.NewMeterProvider().Meter(ServiceName).Float64Histogram(MetricCommandDuration)
	}
	return h
}

// mustPlanBuilds creates the pn.plan.builds histogram. Its explicit boundaries
// come from the shared catalog (otelsetup.PlanBuildsBuckets), so 400 is an exact
// edge; as an advisory they also apply to a meter provider with no otelsetup
// View (in-memory test readers), while otelsetup's own View applies the same
// catalog entry in production.
func mustPlanBuilds(m metric.Meter) metric.Int64Histogram {
	h, err := m.Int64Histogram(
		MetricPlanBuilds,
		metric.WithUnit("{derivation}"),
		metric.WithDescription("Derivations in the nix build plan of one pn build/apply run, by verb."),
		metric.WithExplicitBucketBoundaries(otelsetup.PlanBuildsBuckets...),
	)
	if err != nil {
		h, _ = metricnoop.NewMeterProvider().Meter(ServiceName).Int64Histogram(MetricPlanBuilds)
	}
	return h
}

func mustEvalDuration(m metric.Meter) metric.Float64Histogram {
	h, err := m.Float64Histogram(
		MetricEvalDuration,
		metric.WithUnit("s"),
		metric.WithDescription("Evaluation time of one pn build/apply run: from the start of the nix command to the first plan line nix prints (the proxy for the first realisation starting), or to the end of the run when none is printed; by verb and status."),
	)
	if err != nil {
		h, _ = metricnoop.NewMeterProvider().Meter(ServiceName).Float64Histogram(MetricEvalDuration)
	}
	return h
}

// RecordEval records one pn.eval.duration observation for a build/apply run,
// labelled pn.verb (normalized by PlanVerbLabel, like pn.plan.builds) and status
// (ok or error, like pn.command.duration). d is the run's evaluation time as
// defined on mustEvalDuration. Call it once per run that reached the build step.
func RecordEval(ctx context.Context, verb, status string, d time.Duration) {
	From(ctx).evalDuration.Record(context.WithoutCancel(ctx), d.Seconds(),
		metric.WithAttributes(
			attribute.String(AttrVerb, PlanVerbLabel(verb)),
			attribute.String(AttrStatus, status),
		))
}

// Plan is the size of the nix build plan one build/apply run printed.
type Plan struct {
	// Builds and Fetches are the derivations to build and paths to fetch (0 when
	// nix printed no such plan).
	Builds  int
	Fetches int
	// DownloadMiB is the fetch download size, valid when HasDownload.
	DownloadMiB float64
	HasDownload bool
}

// RecordPlan records one run's plan: pn.plan.build / pn.plan.fetch (and
// pn.plan.download_mib when the fetch message carried a size) on the span in ctx
// (the pn.repo span), and ONE pn.plan.builds observation labelled with the pn.verb
// only. The label carries the same full verb as pn.command.duration
// ("workspace build" / "workspace apply"): a bare "build" / "apply" is normalized
// by PlanVerbLabel, so one pn_verb value means one verb across every pn metric.
// Call it once per run that reached the build step.
func RecordPlan(ctx context.Context, verb string, p Plan) {
	attrs := []attribute.KeyValue{
		attribute.Int(AttrPlanBuild, p.Builds),
		attribute.Int(AttrPlanFetch, p.Fetches),
	}
	if p.HasDownload {
		attrs = append(attrs, attribute.Float64(AttrPlanDownloadMiB, p.DownloadMiB))
	}
	trace.SpanFromContext(ctx).SetAttributes(attrs...)
	From(ctx).planBuilds.Record(context.WithoutCancel(ctx), int64(p.Builds),
		metric.WithAttributes(attribute.String(AttrVerb, PlanVerbLabel(verb))))
}

// PlanVerbLabel returns the pn.verb label value for a rebuild verb: the full
// "workspace <verb>" form pn.command.duration uses. A verb that already starts
// with "workspace " is returned unchanged.
func PlanVerbLabel(verb string) string {
	if strings.HasPrefix(verb, "workspace ") {
		return verb
	}
	return "workspace " + verb
}

// DiskHeadroom is what the disk guard recorded about one build/apply run.
type DiskHeadroom struct {
	FreeBefore, FreeMin, FreeAfter, Required uint64
	AllowanceSource, Verdict                 string
}

// RecordDiskHeadroom records one run's disk-headroom measurements and verdict on
// the span in ctx (the pn.repo span).
func RecordDiskHeadroom(ctx context.Context, d DiskHeadroom) {
	trace.SpanFromContext(ctx).SetAttributes(
		attribute.Int64(AttrDiskFreeBefore, int64(d.FreeBefore)),
		attribute.Int64(AttrDiskFreeMin, int64(d.FreeMin)),
		attribute.Int64(AttrDiskFreeAfter, int64(d.FreeAfter)),
		attribute.Int64(AttrDiskRequired, int64(d.Required)),
		attribute.String(AttrDiskAllowanceSource, d.AllowanceSource),
		attribute.String(AttrDiskVerdict, d.Verdict),
	)
}

// RebuildContext is what a build or apply run records about itself on its
// pn.repo span, so a trace shows the terminal, host, activation tool and
// override set without reading the command line.
type RebuildContext struct {
	Terminal      string
	Hostname      string
	Builder       string
	OverrideCount int
	// Force is apply's --force (always false for build).
	Force bool
}

// RecordRebuildContext sets the rebuild-context attributes on the span in ctx
// (the pn.repo span). A no-op without a recording span.
func RecordRebuildContext(ctx context.Context, rc RebuildContext) {
	trace.SpanFromContext(ctx).SetAttributes(
		attribute.String(AttrTerminal, rc.Terminal),
		attribute.String(AttrHostname, rc.Hostname),
		attribute.String(AttrBuilder, rc.Builder),
		attribute.Int(AttrOverrideCount, rc.OverrideCount),
		attribute.Bool(AttrApplyForce, rc.Force),
	)
}

// RecordApplyDecision sets pn.apply.rebuild and pn.apply.rebuild_reason on the
// span in ctx: apply's skip-gate verdict, or for build the read-only "apply
// would" verdict. reason is one of forced, dirty, head_changed, no_record or
// unchanged (rebuild is false only for unchanged), so a skipped apply (~1 s) is
// distinguishable from a real rebuild.
func RecordApplyDecision(ctx context.Context, rebuild bool, reason string) {
	trace.SpanFromContext(ctx).SetAttributes(
		attribute.Bool(AttrApplyRebuild, rebuild),
		attribute.String(AttrApplyRebuildReason, reason),
	)
}

// RecordExecSubcommand sets pn.exec.subcommand on the span in ctx (the pn.exec
// span); sub comes from the closed allowlist exec.ExecSubcommand.
func RecordExecSubcommand(ctx context.Context, sub string) {
	trace.SpanFromContext(ctx).SetAttributes(attribute.String(AttrExecSubcommand, sub))
}

// RecordExecWrap sets pn.exec.wrapped on the span in ctx (the pn.exec span of a
// call that asked to be wrapped) and, when it was not wrapped, the reason.
func RecordExecWrap(ctx context.Context, wrapped bool, skipReason string) {
	span := trace.SpanFromContext(ctx)
	span.SetAttributes(attribute.Bool(AttrExecWrapped, wrapped))
	if !wrapped && skipReason != "" {
		span.SetAttributes(attribute.String(AttrExecWrapSkipReason, skipReason))
	}
}

// Enabled reports whether telemetry is exporting.
func (t *Telemetry) Enabled() bool { return t != nil && t.enabled }

// Shutdown flushes and releases exporters exactly once, bounded by both ctx
// and ShutdownTimeout. Later calls return the first call's result. Safe on a
// nil or disabled Telemetry.
func (t *Telemetry) Shutdown(ctx context.Context) error {
	if t == nil {
		return nil
	}
	t.once.Do(func() {
		t.mu.Lock()
		t.calls++
		t.mu.Unlock()
		if t.shutdown == nil {
			return
		}
		timeout := t.timeout
		if timeout <= 0 {
			timeout = ShutdownTimeout
		}
		cctx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		t.downErr = t.shutdown(cctx)
	})
	return t.downErr
}

// ShutdownCalls reports how many times the shutdown body actually ran.
func (t *Telemetry) ShutdownCalls() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.calls
}

type ctxKey int

const (
	telemetryKey ctxKey = iota
	verbKey
)

// WithTelemetry stores t in ctx.
func WithTelemetry(ctx context.Context, t *Telemetry) context.Context {
	return context.WithValue(ctx, telemetryKey, t)
}

// From returns the Telemetry stored in ctx, or the no-op Telemetry.
func From(ctx context.Context) *Telemetry {
	if t, ok := ctx.Value(telemetryKey).(*Telemetry); ok && t != nil {
		return t
	}
	return noop
}

var noop = Disabled()

// wallNow is the clock span ends are stamped from (a test seam).
var wallNow = time.Now

// endNow is the End option every pn span is ended with. Without it the SDK
// stamps a span's end as start + time.Since(start), and time.Since reads the
// MONOTONIC clock, which does not advance while the machine sleeps on darwin.
// A pn span that straddles a sleep would then end earlier, in wall-clock
// terms, than the children other processes (pg-nix-log-wrapped) stamp from the
// wall clock, so a child span outlived its parent. Stamping the end from the
// wall clock keeps every process on one timeline.
func endNow() trace.SpanEndOption { return trace.WithTimestamp(wallNow()) }

// VerbSpan is the root pn.verb span plus the data needed to record
// pn.command.duration when it ends.
type VerbSpan struct {
	t     *Telemetry
	span  trace.Span
	verb  string
	start time.Time
	once  sync.Once
}

// StartVerb starts the root pn.verb span. The returned context carries the
// span (so pn.repo / pn.exec nest under it) and the verb name.
func (t *Telemetry) StartVerb(ctx context.Context, verb string) (context.Context, *VerbSpan) {
	ctx, span := t.tracer.Start(ctx, SpanVerb, trace.WithAttributes(attribute.String(AttrVerb, verb)))
	ctx = context.WithValue(ctx, verbKey, verb)
	return ctx, &VerbSpan{t: t, span: span, verb: verb, start: time.Now()}
}

// TraceID returns the root span's trace id as 32 lowercase hex characters, or
// "" for a nil VerbSpan or a no-op tracer (invalid span context). The caller
// feeds it to telemetrycfg.RunState.SetTraceID for the trace hint and the
// events.jsonl run_start/run_end records.
func (v *VerbSpan) TraceID() string {
	if v == nil {
		return ""
	}
	sc := v.span.SpanContext()
	if !sc.TraceID().IsValid() {
		return ""
	}
	return sc.TraceID().String()
}

// TraceIDFromContext returns the trace id of the span in ctx (the pn.repo span
// inside a build or apply run) as 32 lowercase hex characters, or "" when ctx
// carries no valid span (telemetry off). The run log's header records it so a
// retained log can be matched to its trace.
func TraceIDFromContext(ctx context.Context) string {
	sc := trace.SpanFromContext(ctx).SpanContext()
	if !sc.TraceID().IsValid() {
		return ""
	}
	return sc.TraceID().String()
}

// End finishes the root span exactly once: it records the exit code, marks
// the span Error (with error.type) when exitCode != 0, and records
// pn.command.duration with verb and status dimensions. A nil VerbSpan is a
// no-op (a command that never reached PersistentPreRunE, e.g. --help).
func (v *VerbSpan) End(exitCode int, err error) {
	if v == nil {
		return
	}
	v.once.Do(func() {
		status := StatusOK
		v.span.SetAttributes(attribute.Int(AttrExitCode, exitCode))
		if exitCode != 0 {
			status = StatusError
			setExitError(v.span, exitCode, err)
		}
		v.span.End(endNow())
		v.t.commandDuration.Record(context.Background(), time.Since(v.start).Seconds(),
			metric.WithAttributes(
				attribute.String(AttrVerb, v.verb),
				attribute.String(AttrStatus, status),
			))
	})
}

// StartRepo starts a pn.repo span for repo, a child of the current span. The
// returned func ends it and MUST be called exactly once (pass the repo's
// error, or nil).
func StartRepo(ctx context.Context, repo string) (context.Context, func(error)) {
	verb, _ := ctx.Value(verbKey).(string)
	ctx, span := From(ctx).tracer.Start(ctx, SpanRepo, trace.WithAttributes(
		attribute.String(AttrRepo, repo),
		attribute.String(AttrVerb, verb),
	))
	return ctx, func(err error) {
		if err != nil {
			setError(span, err)
		}
		span.End(endNow())
	}
}

// StartExec starts a pn.exec span for a subprocess named name. The returned
// func ends it with the process exit code and error.
func StartExec(ctx context.Context, name string) (context.Context, func(exitCode int, err error)) {
	ctx, span := From(ctx).tracer.Start(ctx, SpanExec, trace.WithAttributes(
		attribute.String(AttrExecutable, name),
	))
	return ctx, func(exitCode int, err error) {
		if err != nil || exitCode != 0 {
			span.SetAttributes(attribute.Int(AttrExitCode, exitCode))
			setExitError(span, exitCode, err)
		} else {
			span.SetAttributes(attribute.Int(AttrExitCode, 0))
		}
		span.End(endNow())
	}
}

// StartHook starts a pn.hook span for one pre or post hook event of a pn
// command (when is "pre" or "post"; name is the command, e.g. "apply"), a child
// of the current span. The returned func ends it with the hook's exit status
// (process.exit.code; 1 when err is non-nil and exitCode is 0) and error, and
// MUST be called exactly once. Hook time otherwise hides in the pn.verb
// duration, outside every pn.repo span.
func StartHook(ctx context.Context, when, name string) (context.Context, func(exitCode int, err error)) {
	ctx, span := From(ctx).tracer.Start(ctx, SpanHook, trace.WithAttributes(
		attribute.String(AttrHookWhen, when),
		attribute.String(AttrHookName, name),
	))
	return ctx, func(exitCode int, err error) {
		if err != nil && exitCode == 0 {
			exitCode = 1
		}
		span.SetAttributes(attribute.Int(AttrExitCode, exitCode))
		if err != nil || exitCode != 0 {
			setExitError(span, exitCode, err)
		}
		span.End(endNow())
	}
}

// RecordUpdateScope sets pn.update.scope on the current span (the pn.verb span
// of a workspace update). A context without a span makes it a no-op.
func RecordUpdateScope(ctx context.Context, scope string) {
	trace.SpanFromContext(ctx).SetAttributes(attribute.String(AttrUpdateScope, scope))
}

// StartRelock starts a pn.relock span for one relock of a repo's flake inputs
// (kind is "siblings" or "flake"), a child of the current span. The returned
// func ends it with the number of inputs moved and the error, and MUST be
// called exactly once.
func StartRelock(ctx context.Context, kind string) (context.Context, func(changed int, err error)) {
	ctx, span := From(ctx).tracer.Start(ctx, SpanRelock, trace.WithAttributes(
		attribute.String(AttrRelockKind, kind),
	))
	return ctx, func(changed int, err error) {
		span.SetAttributes(attribute.Int(AttrRelockChanged, changed))
		if err != nil {
			setError(span, err)
		}
		span.End(endNow())
	}
}

// ULStep is one step update-locks.sh reported with a UL_STEP line: its name,
// outcome, epoch-millisecond start and duration in milliseconds.
type ULStep struct {
	Name, Outcome string
	StartMS, MS   int64
}

// RecordULSteps emits one pn.ul.step span per step, a child of the current span.
// The steps ran in another process, so each span is started at StartMS and ended
// at StartMS+MS (explicit wall-clock times, like every pn span end); a failed or
// aborted step marks its span Error.
func RecordULSteps(ctx context.Context, steps []ULStep) {
	for _, st := range steps {
		_, span := From(ctx).tracer.Start(ctx, SpanULStep,
			trace.WithTimestamp(time.UnixMilli(st.StartMS)),
			trace.WithAttributes(
				attribute.String(AttrULStepName, st.Name),
				attribute.String(AttrULStepOutcome, st.Outcome),
			))
		if st.Outcome == "failed" || st.Outcome == "aborted" {
			span.SetStatus(codes.Error, "update-locks step "+st.Outcome)
		}
		span.End(trace.WithTimestamp(time.UnixMilli(st.StartMS + st.MS)))
	}
}

// RecordToolNotFound emits a pn.exec span for a command pn refused to launch
// because it was found nowhere (exec.ResolveTool). No process ran, so the span
// is instantaneous; it carries the same process.executable.name and
// process.exit.code as a real pn.exec span, plus AttrToolNotFound=true, so the
// refusals are countable next to the exec spans they replace.
func RecordToolNotFound(ctx context.Context, name string, exitCode int, err error) {
	_, span := From(ctx).tracer.Start(ctx, SpanExec, trace.WithAttributes(
		attribute.String(AttrExecutable, name),
		attribute.Bool(AttrToolNotFound, true),
		attribute.Int(AttrExitCode, exitCode),
	))
	setError(span, err)
	span.End(endNow())
}

// signaler is implemented by errors that know the signal that killed the child
// (exec.CommandError, whose os/exec exit status is -1 for a signal death).
type signaler interface{ ExitSignal() string }

// signalFor names the signal behind a failed run, or "" when it was not one: the
// 128+N shell convention for SIGINT (130) and SIGTERM (143), and a -1 exit
// status (os/exec's status for a child killed by a signal), named by the error
// when it knows ("unknown" otherwise).
func signalFor(exitCode int, err error) string {
	switch exitCode {
	case 130:
		return "SIGINT"
	case 143:
		return "SIGTERM"
	case -1:
		var sg signaler
		if errors.As(err, &sg) && sg.ExitSignal() != "" {
			return sg.ExitSignal()
		}
		return "unknown"
	}
	return ""
}

// setExitError marks span as failed like setError, and for a run that ended on
// a signal (signalFor) reports error.type=signal and process.signal instead of
// the Go error type.
func setExitError(span trace.Span, exitCode int, err error) {
	sig := signalFor(exitCode, err)
	if sig == "" {
		setError(span, err)
		return
	}
	span.SetAttributes(
		attribute.String(AttrErrorType, ErrorTypeSignal),
		attribute.String(AttrProcessSignal, sig),
	)
	span.SetStatus(codes.Error, errDesc(err, "terminated by "+sig))
}

// setError marks span as failed with an error.type attribute.
func setError(span trace.Span, err error) {
	errType := "exit_status"
	if err != nil {
		errType = fmt.Sprintf("%T", err)
	}
	span.SetAttributes(attribute.String(AttrErrorType, errType))
	span.SetStatus(codes.Error, errDesc(err, "non-zero exit"))
}

// errDesc is the span status description: err's message capped at 256 bytes, or
// fallback for a nil err.
func errDesc(err error, fallback string) string {
	if err == nil {
		return fallback
	}
	desc := err.Error()
	if len(desc) > 256 {
		desc = desc[:256]
	}
	return desc
}
