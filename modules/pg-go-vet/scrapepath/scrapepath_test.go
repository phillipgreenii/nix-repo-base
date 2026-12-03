package scrapepath_test

import (
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pg-go-vet/scrapepath"
)

// fixtureEnv loads the fixture modules offline: directory replaces need no
// go.sum, and -mod=mod overrides the vendor mode mkGoTest sets.
var fixtureEnv = []string{"GOFLAGS=-mod=mod", "GOPROXY=off", "GOWORK=off", "GOTOOLCHAIN=local"}

const anchor = " (" + scrapepath.DocAnchor + ")"

func run(t *testing.T, c string) ([]scrapepath.Diagnostic, error) {
	t.Helper()
	return scrapepath.Run(scrapepath.Config{
		Dir:      filepath.Join("..", "testdata", c),
		Env:      fixtureEnv,
		Patterns: []string{"./..."},
	})
}

// lines renders each diagnostic as "file:line: message" without the column or
// the doc anchor, and checks that every message ends with the anchor.
func lines(t *testing.T, diags []scrapepath.Diagnostic) []string {
	t.Helper()
	out := []string{}
	for _, d := range diags {
		if !strings.HasSuffix(d.Message, anchor) {
			t.Errorf("message does not end with the doc anchor: %q", d.Message)
		}
		out = append(out, d.File+":"+strconv.Itoa(d.Line)+": "+strings.TrimSuffix(d.Message, anchor))
	}
	return out
}

func check(t *testing.T, c string, want ...string) {
	t.Helper()
	diags, err := run(t, c)
	if err != nil {
		t.Fatalf("%s: %v", c, err)
	}
	got := lines(t, diags)
	if want == nil {
		want = []string{}
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("%s: diagnostics differ\n got: %s\nwant: %s", c, strings.Join(got, "\n      "), strings.Join(want, "\n      "))
	}
}

func TestExpectedDiagnostics(t *testing.T) {
	const run = "(*os/exec.Cmd).Run"
	const cmd = "os/exec.Command"
	tests := []struct {
		name string
		c    string
		want []string
	}{
		{"a fsmonitor shape", "a", []string{
			"a.go:12: scrapepath: fixture/a.Wrap$1 -> fixture/a.slow -> " + run,
			"a.go:12: scrapepath: fixture/a.Wrap$1 -> fixture/a.slow -> " + cmd,
		}},
		{"b chrome-tabs shape", "b", []string{
			"b.go:17: scrapepath: (*fixture/b.Tabs).Collect -> (*fixture/b.Tabs).Get -> fixture/b.real -> (*os/exec.Cmd).Output",
			"b.go:17: scrapepath: (*fixture/b.Tabs).Collect -> (*fixture/b.Tabs).Get -> fixture/b.real -> os/exec.CommandContext",
		}},
		{"c pg-connector shape across packages", "c", []string{
			"c.go:19: scrapepath: fixture/c.Register$1 -> db.Count -> (*database/sql.DB).QueryRowContext",
		}},
		{"d Collect calls a cmdrun.Runner", "d", []string{
			"d.go:15: scrapepath: (*fixture/d.C).Collect -> github.com/phillipgreenii/x/cmdrun.Runner",
		}},
		{"e NewGaugeFunc with filepath.WalkDir", "e", []string{
			"e.go:11: scrapepath: fixture/e.Register$1 -> path/filepath.WalkDir",
		}},
		{"f WithInt64Callback with http.Get", "f", []string{
			"f.go:11: scrapepath: fixture/f.Register$1 -> net/http.Get",
		}},
		{"r func passed to sync.Once.Do", "r", []string{
			"r.go:14: scrapepath: fixture/r.Register$1 -> fixture/r.Register$1$1 -> " + run,
			"r.go:14: scrapepath: fixture/r.Register$1 -> fixture/r.Register$1$1 -> " + cmd,
		}},
		{"t second command wires a direct reader (pinned over-approximation)", "t", []string{
			"t.go:24: scrapepath: fixture/t.Register$1 -> fixture/t.direct -> " + run,
			"t.go:24: scrapepath: fixture/t.Register$1 -> fixture/t.direct -> " + cmd,
		}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) { check(t, tc.c, tc.want...) })
	}
}

func TestNoDiagnostic(t *testing.T) {
	for _, tc := range []struct{ name, c string }{
		{"g Holder-only handler", "g"},
		{"h exec behind a go loop", "h"},
		{"h2 pg-gwm shape: go plus select on ctx.Done", "h2"},
		{"i pg-desk bounded shape", "i"},
		{"j sinks in _test.go files", "j"},
		{"k os.Stat", "k"},
		{"s func passed to WaitGroup.Go", "s"},
	} {
		t.Run(tc.name, func(t *testing.T) { check(t, tc.c) })
	}
}

func TestDirectives(t *testing.T) {
	t.Run("l valid directive suppresses", func(t *testing.T) { check(t, "l") })
	t.Run("m missing test makes it invalid", func(t *testing.T) {
		check(
			t, "m",
			"m.go:10: scrapepath: invalid //scrapepath:offpath directive: test TestMissing is not defined in an untagged _test.go file in this directory",
			"m.go:11: scrapepath: fixture/m.Register$1 -> (*os/exec.Cmd).Run",
			"m.go:11: scrapepath: fixture/m.Register$1 -> os/exec.Command",
		)
	})
	t.Run("u bounded is rejected and suppresses nothing", func(t *testing.T) {
		check(
			t, "u",
			"u.go:10: scrapepath: invalid //scrapepath:bounded directive: bounded is no longer accepted: collection work MUST NOT run on the scrape path, serve a snapshot a background pass built (use offpath only when just a background builder runs the root)",
			"u.go:11: scrapepath: fixture/u.Register$1 -> (*os/exec.Cmd).Run",
			"u.go:11: scrapepath: fixture/u.Register$1 -> os/exec.Command",
		)
	})
	t.Run("n unused directive is reported", func(t *testing.T) {
		check(t, "n", "n.go:6: scrapepath: unused //scrapepath:offpath directive: no diagnostic on this line or the next")
	})
	t.Run("o no reason makes it invalid", func(t *testing.T) {
		check(
			t, "o",
			"o.go:10: scrapepath: invalid //scrapepath:offpath directive: missing reason",
			"o.go:11: scrapepath: fixture/o.Register$1 -> (*os/exec.Cmd).Run",
			"o.go:11: scrapepath: fixture/o.Register$1 -> os/exec.Command",
		)
	})
}

func TestSP2(t *testing.T) {
	const tail = " holds a metrics root but no untagged _test.go file calls scrapetest.ScrapeNotBlocked or scrapetest.CollectNotBlocked"
	t.Run("p no scrapetest call is reported", func(t *testing.T) {
		check(t, "p", "p.go:6: scrapepath: directory ."+tail)
	})
	t.Run("q one untagged call in package p_test with a renamed import is not", func(t *testing.T) { check(t, "q") })
	t.Run("q integration-tagged call is still reported", func(t *testing.T) {
		check(t, "q_tagged", "q.go:6: scrapepath: directory ."+tail)
	})
	t.Run("q a darwin-only constraint counts", func(t *testing.T) { check(t, "q_darwin") })
	t.Run("q2 a call in a different package does not satisfy another", func(t *testing.T) {
		check(t, "q2", "other/other.go:6: scrapepath: directory other"+tail)
	})
}

func TestDeterministicOutput(t *testing.T) {
	for _, c := range []string{"a", "c", "r"} {
		first, err := run(t, c)
		if err != nil {
			t.Fatal(err)
		}
		second, err := run(t, c)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(first, second) {
			t.Errorf("%s: two runs differ:\n%v\n%v", c, first, second)
		}
	}
}

func TestLoadErrorIsNeverAPass(t *testing.T) {
	diags, err := run(t, "bad")
	if err == nil || !scrapepath.IsLoadError(err) {
		t.Fatalf("want a load error, got diags=%v err=%v", diags, err)
	}
}
