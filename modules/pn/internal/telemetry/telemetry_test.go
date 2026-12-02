package telemetry_test

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/phillipgreenii/x/otelsetup"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	oteltrace "go.opentelemetry.io/otel/trace"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry"
	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/telemetry/telemetrytest"
)

func attrOf(s sdktrace.ReadOnlySpan, key string) (attribute.Value, bool) {
	for _, kv := range s.Attributes() {
		if string(kv.Key) == key {
			return kv.Value, true
		}
	}
	return attribute.Value{}, false
}

func TestSpanHierarchyAndAttributes(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)

	ctx, verb := tel.StartVerb(ctx, "workspace status")
	rctx, endRepo := telemetry.StartRepo(ctx, "repo-a")
	_, endExec := telemetry.StartExec(rctx, "git")
	endExec(0, nil)
	endRepo(nil)
	verb.End(0, nil)

	vs, rs, es := rec.ByName("pn.verb"), rec.ByName("pn.repo"), rec.ByName("pn.exec")
	if len(vs) != 1 || len(rs) != 1 || len(es) != 1 {
		t.Fatalf("span counts verb/repo/exec = %d/%d/%d, want 1/1/1", len(vs), len(rs), len(es))
	}
	if rs[0].Parent().SpanID() != vs[0].SpanContext().SpanID() {
		t.Error("pn.repo is not a child of pn.verb")
	}
	if es[0].Parent().SpanID() != rs[0].SpanContext().SpanID() {
		t.Error("pn.exec is not a child of pn.repo")
	}
	if rs[0].Parent().TraceID() != vs[0].SpanContext().TraceID() {
		t.Error("pn.repo is in a different trace")
	}
	if v, ok := attrOf(rs[0], "pn.repo"); !ok || v.AsString() != "repo-a" {
		t.Errorf("pn.repo attr = %v", v)
	}
	if v, ok := attrOf(rs[0], "pn.verb"); !ok || v.AsString() != "workspace status" {
		t.Errorf("pn.repo verb attr = %v", v)
	}
	if v, ok := attrOf(es[0], "process.executable.name"); !ok || v.AsString() != "git" {
		t.Errorf("pn.exec executable attr = %v", v)
	}
	if v, ok := attrOf(es[0], "process.exit.code"); !ok || v.AsInt64() != 0 {
		t.Errorf("pn.exec exit code attr = %v", v)
	}
	for _, s := range []sdktrace.ReadOnlySpan{vs[0], rs[0], es[0]} {
		if s.SpanKind().String() != "internal" {
			t.Errorf("%s kind = %v, want internal", s.Name(), s.SpanKind())
		}
		if s.Status().Code == codes.Error {
			t.Errorf("%s unexpectedly Error", s.Name())
		}
	}
}

func TestFailureMarksSpansError(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace build")
	_, endExec := telemetry.StartExec(ctx, "nix")
	endExec(2, errors.New("nix exited 2"))
	verb.End(2, errors.New("build failed"))

	for _, name := range []string{"pn.exec", "pn.verb"} {
		ss := rec.ByName(name)
		if len(ss) != 1 {
			t.Fatalf("%s spans = %d", name, len(ss))
		}
		if ss[0].Status().Code != codes.Error {
			t.Errorf("%s status = %v, want Error", name, ss[0].Status().Code)
		}
		if _, ok := attrOf(ss[0], "error.type"); !ok {
			t.Errorf("%s missing error.type", name)
		}
		if v, ok := attrOf(ss[0], "process.exit.code"); !ok || v.AsInt64() != 2 {
			t.Errorf("%s exit code = %v", name, v)
		}
	}
}

func TestVerbEndRecordsDurationMetricOnce(t *testing.T) {
	tel, rec := telemetrytest.New()
	_, verb := tel.StartVerb(context.Background(), "workspace status")
	verb.End(0, nil)
	verb.End(0, nil) // idempotent

	rm := rec.Metrics(t)
	var found bool
	for _, sm := range rm.ScopeMetrics {
		for _, m := range sm.Metrics {
			if m.Name != "pn.command.duration" {
				continue
			}
			found = true
			if m.Unit != "s" {
				t.Errorf("unit = %q, want s", m.Unit)
			}
			h, ok := m.Data.(metricdata.Histogram[float64])
			if !ok {
				t.Fatalf("data type %T, want Histogram[float64]", m.Data)
			}
			if len(h.DataPoints) != 1 || h.DataPoints[0].Count != 1 {
				t.Fatalf("datapoints = %+v, want exactly one with count 1", h.DataPoints)
			}
			dp := h.DataPoints[0]
			if v, _ := dp.Attributes.Value("pn.verb"); v.AsString() != "workspace status" {
				t.Errorf("verb dim = %q", v.AsString())
			}
			if v, _ := dp.Attributes.Value("status"); v.AsString() != "ok" {
				t.Errorf("status dim = %q", v.AsString())
			}
			if _, has := dp.Attributes.Value("pn.repo"); has {
				t.Error("repo MUST NOT be a dimension of the per-command histogram")
			}
		}
	}
	if !found {
		t.Fatal("pn.command.duration not recorded")
	}
}

func TestFailedVerbRecordsErrorStatus(t *testing.T) {
	tel, rec := telemetrytest.New()
	_, verb := tel.StartVerb(context.Background(), "workspace push")
	verb.End(1, errors.New("boom"))
	rm := rec.Metrics(t)
	h := rm.ScopeMetrics[0].Metrics[0].Data.(metricdata.Histogram[float64])
	if v, _ := h.DataPoints[0].Attributes.Value("status"); v.AsString() != "error" {
		t.Errorf("status dim = %q, want error", v.AsString())
	}
}

func TestNilVerbSpanEndIsNoop(t *testing.T) {
	var v *telemetry.VerbSpan
	v.End(1, errors.New("x")) // MUST NOT panic
}

func TestNoTelemetryInContextIsNoop(t *testing.T) {
	ctx, endRepo := telemetry.StartRepo(context.Background(), "r")
	_, endExec := telemetry.StartExec(ctx, "git")
	endExec(1, errors.New("x"))
	endRepo(errors.New("y"))
}

func TestShutdownRunsOnceAndReturnsFirstResult(t *testing.T) {
	tel, rec := telemetrytest.New()
	rec.ShutdownErr = errors.New("flush failed")
	err1 := tel.Shutdown(context.Background())
	err2 := tel.Shutdown(context.Background())
	if err1 == nil || err2 == nil || err1.Error() != err2.Error() {
		t.Errorf("shutdown results = %v / %v, want same non-nil error", err1, err2)
	}
	if rec.ShutdownCount() != 1 || tel.ShutdownCalls() != 1 {
		t.Errorf("shutdown ran %d (hook) / %d (guard) times, want 1", rec.ShutdownCount(), tel.ShutdownCalls())
	}
}

func TestShutdownNilSafe(t *testing.T) {
	var tel *telemetry.Telemetry
	if err := tel.Shutdown(context.Background()); err != nil {
		t.Errorf("nil Shutdown = %v", err)
	}
}

// The no-op path MUST make zero network connections, leave no goroutines
// behind and create no file under HOME.
func TestNoopPath_NoConnectionsNoGoroutinesNoFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, "xdg"))
	t.Setenv("XDG_STATE_HOME", filepath.Join(home, "state"))

	lis, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lis.Close() }()
	var conns atomic.Int32
	go func() {
		for {
			c, err := lis.Accept()
			if err != nil {
				return
			}
			conns.Add(1)
			_ = c.Close()
		}
	}()
	// Even with the listener's address present in the environment, an unset
	// endpoint MUST resolve to no-op. (A decoy: nothing may be dialed.)
	t.Setenv("PN_TEST_DECOY_ENDPOINT", lis.Addr().String())

	before := runtime.NumGoroutine()
	// telemetrycfg resolves no endpoint -> New gets "".
	tel, err := telemetry.New(context.Background(), "test", "")
	if err != nil {
		t.Fatal(err)
	}
	if tel.Enabled() {
		t.Fatal("telemetry enabled with empty endpoint")
	}
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace status")
	rctx, endRepo := telemetry.StartRepo(ctx, "r")
	_, endExec := telemetry.StartExec(rctx, "git")
	endExec(0, nil)
	endRepo(nil)
	verb.End(0, nil)
	if err := tel.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}

	time.Sleep(100 * time.Millisecond) // let any (forbidden) dial land
	if n := conns.Load(); n != 0 {
		t.Errorf("no-op path made %d connections, want 0", n)
	}
	if after := runtime.NumGoroutine(); after > before {
		t.Errorf("goroutines %d -> %d, want no growth", before, after)
	}
	entries, _ := os.ReadDir(home)
	if len(entries) != 0 {
		t.Errorf("no-op path created files under HOME: %v", entries)
	}
}

// With a spool directory, a verb's spans and the duration metric land as valid
// OTLP-JSON files under traces/ and metrics/.
func TestEnabled_WritesSpoolFiles(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "otel-spool")
	tel, err := telemetry.New(context.Background(), "test", dir)
	if err != nil {
		t.Fatal(err)
	}
	if !tel.Enabled() {
		t.Fatal("telemetry not enabled")
	}
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace status")
	_, endRepo := telemetry.StartRepo(ctx, "r")
	endRepo(nil)
	verb.End(0, nil)
	if err := tel.Shutdown(context.Background()); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	for _, sub := range []string{"traces", "metrics"} {
		files, _ := filepath.Glob(filepath.Join(dir, sub, "*.jsonl"))
		if len(files) == 0 {
			t.Fatalf("no spool file under %s/%s", dir, sub)
		}
		for _, f := range files {
			b, err := os.ReadFile(f)
			if err != nil {
				t.Fatal(err)
			}
			for _, line := range strings.Split(strings.TrimSpace(string(b)), "\n") {
				if !json.Valid([]byte(line)) {
					t.Errorf("%s: invalid JSON line %q", f, line)
				}
			}
		}
	}
}

// An unwritable spool directory MUST NOT hang or fail pn: Shutdown is bounded,
// and the failure reaches the caller through WithOnError.
func TestSpoolUnwritable_ShutdownBoundedAndReported(t *testing.T) {
	blocker := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(blocker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	var errs atomic.Int32
	tel, err := telemetry.New(context.Background(), "test", filepath.Join(blocker, "otel-spool"),
		otelsetup.WithOnError(func(error) { errs.Add(1) }))
	if err != nil {
		t.Skipf("Init rejected the unwritable directory up front: %v", err)
	}
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	_, verb := tel.StartVerb(ctx, "workspace status")
	verb.End(0, nil)

	start := time.Now()
	_ = tel.Shutdown(context.Background())
	if d := time.Since(start); d > telemetry.ShutdownTimeout+2*time.Second {
		t.Errorf("Shutdown took %v with an unwritable spool, want <= ~%v", d, telemetry.ShutdownTimeout)
	}
	if errs.Load() == 0 {
		t.Error("OnError was not called for an unwritable spool directory")
	}
}

// The production bound is part of the contract: New uses ShutdownTimeout, and
// that value is 3 seconds.
func TestShutdownTimeout_ProductionDefaultUnchanged(t *testing.T) {
	if telemetry.ShutdownTimeout != 3*time.Second {
		t.Errorf("ShutdownTimeout = %v, want 3s", telemetry.ShutdownTimeout)
	}
}

// pn.plan.builds carries the catalog's boundaries (400 an exact edge), is
// labelled by verb only and works on the no-op Telemetry.
func TestRecordPlan_HistogramAndSpanAttributes(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, end := telemetry.StartRepo(ctx, "terminal")
	telemetry.RecordPlan(ctx, "apply", telemetry.Plan{Builds: 423, Fetches: 5, DownloadMiB: 2.5, HasDownload: true})
	end(nil)

	spans := rec.ByName(telemetry.SpanRepo)
	if len(spans) != 1 {
		t.Fatalf("spans = %d", len(spans))
	}
	got := map[string]any{}
	for _, a := range spans[0].Attributes() {
		got[string(a.Key)] = a.Value.AsInterface()
	}
	if got["pn.plan.build"] != int64(423) || got["pn.plan.fetch"] != int64(5) || got["pn.plan.download_mib"] != 2.5 {
		t.Errorf("attributes = %v", got)
	}

	var h metricdata.Histogram[int64]
	for _, sm := range rec.Metrics(t).ScopeMetrics {
		for _, m := range sm.Metrics {
			if m.Name == telemetry.MetricPlanBuilds {
				h = m.Data.(metricdata.Histogram[int64])
			}
		}
	}
	if len(h.DataPoints) != 1 || h.DataPoints[0].Sum != 423 || h.DataPoints[0].Attributes.Len() != 1 {
		t.Fatalf("histogram = %+v", h.DataPoints)
	}
	if !slices.Contains(h.DataPoints[0].Bounds, 400.0) {
		t.Errorf("bounds %v lack 400", h.DataPoints[0].Bounds)
	}

	// No-op Telemetry and a context without a span must not panic.
	telemetry.RecordPlan(context.Background(), "build", telemetry.Plan{})
}

// RecordEval records seconds, labelled with the full workspace verb and status.
func TestRecordEval_SecondsVerbAndStatus(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	telemetry.RecordEval(ctx, "build", telemetry.StatusError, 2500*time.Millisecond)
	var h metricdata.Histogram[float64]
	for _, sm := range rec.Metrics(t).ScopeMetrics {
		for _, m := range sm.Metrics {
			if m.Name == telemetry.MetricEvalDuration {
				h = m.Data.(metricdata.Histogram[float64])
			}
		}
	}
	if len(h.DataPoints) != 1 || h.DataPoints[0].Sum != 2.5 || h.DataPoints[0].Count != 1 {
		t.Fatalf("histogram = %+v", h.DataPoints)
	}
	attrs := h.DataPoints[0].Attributes
	if v, _ := attrs.Value(telemetry.AttrVerb); v.AsString() != "workspace build" {
		t.Errorf("pn.verb = %q", v.AsString())
	}
	if v, _ := attrs.Value(telemetry.AttrStatus); v.AsString() != telemetry.StatusError {
		t.Errorf("status = %q", v.AsString())
	}
	telemetry.RecordEval(context.Background(), "apply", telemetry.StatusOK, time.Second) // no-op Telemetry must not panic
}

// Every metric pn creates MUST be in the shared catalog (the dashboard lint
// checks PromQL names against it), and pn.plan.builds carries its boundaries
// there.
func TestMetricNamesAreInTheSharedCatalog(t *testing.T) {
	for _, name := range []string{telemetry.MetricCommandDuration, telemetry.MetricPlanBuilds, telemetry.MetricEvalDuration} {
		i := slices.IndexFunc(otelsetup.Metrics, func(m otelsetup.MetricSpec) bool { return m.Name == name })
		if i < 0 {
			t.Errorf("%s is not in otelsetup.Metrics", name)
		}
	}
	for _, m := range otelsetup.Metrics {
		if m.Name == telemetry.MetricPlanBuilds && !slices.Contains(m.Buckets, 400.0) {
			t.Errorf("catalog buckets for %s = %v, want an exact 400 edge", m.Name, m.Buckets)
		}
	}
}

// pn.plan.builds MUST use the same pn.verb values as pn.command.duration
// ("workspace build" / "workspace apply"): no bare build/apply series may sit
// beside them.
func TestRecordPlan_VerbLabelIsFullWorkspaceVerb(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	for _, verb := range []string{"build", "apply", "workspace build", "workspace apply"} {
		telemetry.RecordPlan(ctx, verb, telemetry.Plan{Builds: 1})
	}
	got := map[string]bool{}
	for _, sm := range rec.Metrics(t).ScopeMetrics {
		for _, m := range sm.Metrics {
			if m.Name != telemetry.MetricPlanBuilds {
				continue
			}
			for _, dp := range m.Data.(metricdata.Histogram[int64]).DataPoints {
				v, _ := dp.Attributes.Value("pn.verb")
				got[v.AsString()] = true
			}
		}
	}
	want := map[string]bool{"workspace build": true, "workspace apply": true}
	if !maps.Equal(got, want) {
		t.Errorf("pn.verb values = %v, want exactly %v", got, want)
	}
}

// A pn span that straddles a machine sleep must still end after a child that
// another process (pg-nix-log-wrapped) stamps from the wall clock. The SDK
// default derives a span's end from the monotonic clock, which stops during
// sleep, so the pn parent used to end early and the wrapper's child outlived it.
func TestSpansEndOnTheWallClockAcrossASleep(t *testing.T) {
	const slept = 2 * time.Hour
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace update")
	rctx, endRepo := telemetry.StartRepo(ctx, "repo-a")
	ectx, endExec := telemetry.StartExec(rctx, "./update-locks.sh")

	// The machine "sleeps": the wall clock jumps, the monotonic clock does not.
	wake := time.Now().Add(slept)
	defer telemetry.SetWallNow(func() time.Time { return wake })()

	// The wrapper's span, a child of the pn.exec span, ends at the wall time.
	cp := sdktrace.NewTracerProvider()
	_, child := cp.Tracer("wrapper").Start(ectx, "nix.invocation")
	child.End(oteltrace.WithTimestamp(wake))

	endExec(0, nil)
	endRepo(nil)
	verb.End(0, nil)

	es := rec.ByName("pn.exec")
	if len(es) != 1 {
		t.Fatalf("pn.exec spans = %d, want 1", len(es))
	}
	for _, s := range []sdktrace.ReadOnlySpan{es[0], rec.ByName("pn.repo")[0], rec.ByName("pn.verb")[0]} {
		if got := s.EndTime().Sub(s.StartTime()); got < slept {
			t.Errorf("%s lasted %v, want at least the %v slept (end stamped from the monotonic clock)", s.Name(), got, slept)
		}
	}
	if wake.After(es[0].EndTime()) {
		t.Errorf("child span ends %v, after its pn.exec parent at %v", wake, es[0].EndTime())
	}
}

func TestStartRelock(t *testing.T) {
	pinned := time.Now().Add(3 * time.Hour)
	defer telemetry.SetWallNow(func() time.Time { return pinned })()

	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace update")
	_, end := telemetry.StartRelock(ctx, "flake")
	end(2, nil)
	_, endErr := telemetry.StartRelock(ctx, "siblings")
	endErr(0, errors.New("boom"))
	verb.End(0, nil)

	ss := rec.ByName("pn.relock")
	if len(ss) != 2 {
		t.Fatalf("pn.relock spans = %d, want 2", len(ss))
	}
	ok := ss[0]
	if ok.Parent().SpanID() != rec.ByName("pn.verb")[0].SpanContext().SpanID() {
		t.Errorf("pn.relock is not a child of the current span")
	}
	if v, found := attrOf(ok, "pn.relock.kind"); !found || v.AsString() != "flake" {
		t.Errorf("kind = %v", v)
	}
	if v, found := attrOf(ok, "pn.relock.changed"); !found || v.AsInt64() != 2 {
		t.Errorf("changed = %v", v)
	}
	if ok.Status().Code == codes.Error {
		t.Errorf("success span has Error status")
	}
	if !ok.EndTime().Equal(pinned) {
		t.Errorf("end = %v, want pinned %v", ok.EndTime(), pinned)
	}
	if ss[1].Status().Code != codes.Error {
		t.Errorf("failed span status = %v, want Error", ss[1].Status().Code)
	}
}

func TestRecordUpdateScope(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace update")
	telemetry.RecordUpdateScope(ctx, "flake")
	verb.End(0, nil)

	vs := rec.ByName("pn.verb")
	if len(vs) != 1 {
		t.Fatalf("pn.verb spans = %d, want 1", len(vs))
	}
	if v, found := attrOf(vs[0], "pn.update.scope"); !found || v.AsString() != "flake" {
		t.Errorf("pn.update.scope = %v (found=%v), want flake", v, found)
	}
}

func TestRecordUpdateScope_NoSpanIsNoop(t *testing.T) {
	telemetry.RecordUpdateScope(context.Background(), "full") // must not panic
}

func TestRecordULSteps(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	ctx, verb := tel.StartVerb(ctx, "workspace update")
	steps := []telemetry.ULStep{
		{Name: "a", Outcome: "ok", StartMS: 1_700_000_000_000, MS: 1500},
		{Name: "b", Outcome: "failed", StartMS: 1_700_000_002_000, MS: 40},
		{Name: "c", Outcome: "aborted", StartMS: 1_700_000_003_000, MS: 0},
		{Name: "d", Outcome: "transient", StartMS: 1_700_000_004_000, MS: 9},
	}
	telemetry.RecordULSteps(ctx, steps)
	verb.End(0, nil)

	ss := rec.ByName("pn.ul.step")
	if len(ss) != len(steps) {
		t.Fatalf("pn.ul.step spans = %d, want %d", len(ss), len(steps))
	}
	parent := rec.ByName("pn.verb")[0].SpanContext().SpanID()
	for i, s := range ss {
		st := steps[i]
		if want := time.UnixMilli(st.StartMS); !s.StartTime().Equal(want) {
			t.Errorf("%s start = %v, want %v", st.Name, s.StartTime(), want)
		}
		if want := time.UnixMilli(st.StartMS + st.MS); !s.EndTime().Equal(want) {
			t.Errorf("%s end = %v, want %v", st.Name, s.EndTime(), want)
		}
		if s.Parent().SpanID() != parent {
			t.Errorf("%s is not a child of the current span", st.Name)
		}
		if len(s.Attributes()) != 2 {
			t.Errorf("%s attributes = %v, want exactly name and outcome", st.Name, s.Attributes())
		}
		if v, ok := attrOf(s, "pn.ul.step.name"); !ok || v.AsString() != st.Name {
			t.Errorf("%s name attr = %v", st.Name, v)
		}
		if v, ok := attrOf(s, "pn.ul.step.outcome"); !ok || v.AsString() != st.Outcome {
			t.Errorf("%s outcome attr = %v", st.Name, v)
		}
		wantErr := st.Outcome == "failed" || st.Outcome == "aborted"
		if got := s.Status().Code == codes.Error; got != wantErr {
			t.Errorf("%s error status = %v, want %v", st.Name, got, wantErr)
		}
	}
}

func TestRecordULSteps_NilRecordsNothing(t *testing.T) {
	tel, rec := telemetrytest.New()
	ctx := telemetry.WithTelemetry(context.Background(), tel)
	telemetry.RecordULSteps(ctx, nil)
	if n := len(rec.ByName("pn.ul.step")); n != 0 {
		t.Errorf("pn.ul.step spans = %d, want 0", n)
	}
}
