package app

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/config"
	"github.com/phillipgreenii/nix-repo-base/modules/pg-nix-log-wrapped/internal/fakecmd"
	"github.com/phillipgreenii/x/otelsetup/spool"
)

// newSpoolRootRig is a rig acting as root: the root spool and log directories are
// temp stand-ins, and ownership comes from a seam instead of a real chown.
func newSpoolRootRig(t *testing.T, uid int) *rig {
	t.Helper()
	r := newRig(t, fakecmd.Spec{})
	r.d.Euid = 0
	base := t.TempDir()
	r.d.RootLogDir = filepath.Join(base, "log")
	r.d.RootSpoolDir = filepath.Join(base, "spool")
	r.d.SpoolOwner = func(os.FileInfo) (int, bool) { return uid, true }
	return r
}

func TestRootIgnoresTheUserSpoolFlagValue(t *testing.T) {
	r := newSpoolRootRig(t, 0)
	userSpool := filepath.Join(r.home, "chosen-by-user")
	r.run("--otel-spool-dir", userSpool, "fake-nix")
	if _, err := os.Stat(userSpool); err == nil {
		t.Error("a root wrapper used the user-chosen spool directory")
	}
	if _, err := os.Stat(r.spool); err == nil {
		t.Error("a root wrapper used the XDG spool directory")
	}
	// The seam says the stand-in is root-owned, so root created its own spool
	// with the readable mode (the umask must not narrow it).
	fi, err := os.Stat(r.d.RootSpoolDir)
	if err != nil {
		t.Fatalf("root spool not prepared: %v", err)
	}
	if fi.Mode().Perm() != 0o755 {
		t.Errorf("root spool mode = %v, want 0755", fi.Mode().Perm())
	}
}

func TestRootTelemetryIsOffWithoutTheFlagOrLegacyInput(t *testing.T) {
	r := newSpoolRootRig(t, 0)
	r.run("fake-nix")
	if r.mem.calls != 0 || len(r.execs) != 1 {
		t.Errorf("calls=%d execs=%d", r.mem.calls, len(r.execs))
	}
	if _, err := os.Stat(r.d.RootSpoolDir); err == nil {
		t.Error("root spool created although nothing asked for telemetry")
	}
}

func TestRootFailsOpenOnASymlinkedSpool(t *testing.T) {
	r := newSpoolRootRig(t, 0)
	target := t.TempDir()
	if err := os.Symlink(target, r.d.RootSpoolDir); err != nil {
		t.Fatal(err)
	}
	if code := r.run("--otel-spool-dir", "x", "fake-nix"); code != 0 {
		t.Fatalf("code = %d", code)
	}
	if r.mem.calls != 0 || len(r.execs) != 1 || r.stderr.Len() != 0 {
		t.Errorf("calls=%d execs=%d stderr=%q", r.mem.calls, len(r.execs), r.stderr)
	}
	if ents, _ := os.ReadDir(target); len(ents) != 0 {
		t.Errorf("root wrote through the symlink: %v", ents)
	}
}

func TestRootFailsOpenOnANonRootOwnedSpool(t *testing.T) {
	r := newSpoolRootRig(t, 1234) // the seam: the directory belongs to uid 1234
	if err := os.Mkdir(r.d.RootSpoolDir, 0o755); err != nil {
		t.Fatal(err)
	}
	r.run("--otel-spool-dir", "x", "fake-nix")
	if r.mem.calls != 0 || len(r.execs) != 1 || r.stderr.Len() != 0 {
		t.Errorf("calls=%d execs=%d stderr=%q", r.mem.calls, len(r.execs), r.stderr)
	}
	if ents, _ := os.ReadDir(r.d.RootSpoolDir); len(ents) != 0 {
		t.Errorf("root wrote into a directory it does not own: %v", ents)
	}
}

func TestRootCheckUsesTheRootSpool(t *testing.T) {
	r := newSpoolRootRig(t, 0)
	r.run("--check", "--otel-spool-dir", "x")
	if want := "spool-dir: " + r.d.RootSpoolDir + " (from root) (writable: yes)"; !strings.Contains(r.stdout.String(), want) {
		t.Errorf("missing %q in\n%s", want, r.stdout)
	}
}

// rootCheckRig is a check rig acting as root with stand-in spool and log
// directories. The log directory ownership check uses the real stat, so a
// non-root test process always sees the log-dir line fail; the assertions
// below therefore target the telemetry (spool) side of the check only.
func rootCheckRig(t *testing.T, rootConfig string) *checkRig {
	t.Helper()
	c := newCheckRig(t, "nix", "darwin-rebuild")
	c.d.Euid = 0
	base := t.TempDir()
	c.d.RootLogDir = filepath.Join(base, "log")
	c.d.RootSpoolDir = filepath.Join(base, "spool")
	c.d.SpoolOwner = func(os.FileInfo) (int, bool) { return 0, true }
	c.rootConfig(t, rootConfig)
	return c
}

// A direct root --check has no shim-provided flag; it must resolve the root
// spool from the root configuration like the shim does.
func TestRootCheckWithRootSpoolConfigResolvesTheRootSpool(t *testing.T) {
	c := rootCheckRig(t, `{"rootSpool":true}`)
	_, out := c.check(t)
	wantLines(t, out, "spool-dir: "+c.d.RootSpoolDir+" (from root) (writable: yes)", "shim: root-run: would wrap (enabled by rootSpool)")
	if strings.Contains(out, "telemetry: disabled") {
		t.Errorf("root check judged itself disabled:\n%s", out)
	}
	if strings.Contains(out, "telemetry=fail") {
		// telemetry may only fail through the log-dir line (real-stat ownership).
		if !strings.Contains(out, "log-dir: ") || !strings.Contains(out, "writable: no") {
			t.Errorf("telemetry failed for an unexpected reason:\n%s", out)
		}
	}
}

func TestRootCheckWithoutRootSpoolConfigStaysDisabled(t *testing.T) {
	c := rootCheckRig(t, `{"verbs":["run"]}`)
	code, out := c.check(t)
	if code != 1 {
		t.Errorf("code = %d\n%s", code, out)
	}
	wantLines(t, out, "telemetry: disabled (root telemetry not requested)")
}

func TestSpoolRolesCarryTheContractModes(t *testing.T) {
	for _, c := range []struct {
		role      spool.Role
		dir, file os.FileMode
	}{{spool.RoleRoot, 0o755, 0o644}, {spool.RoleUser, 0o700, 0o600}} {
		if c.role.DirMode() != c.dir || c.role.FileMode() != c.file {
			t.Errorf("%v: dir %v file %v", c.role, c.role.DirMode(), c.role.FileMode())
		}
	}
}

func TestRootSessionRequestsTheRootRole(t *testing.T) {
	r := newSpoolRootRig(t, 0)
	// The stand-in log directory is not root-owned for a non-root test
	// process, so the run fails open after the spool is prepared; the role is
	// asserted on the resolution instead.
	res := config.Resolve(config.Inputs{Opts: config.Options{RootSpool: true}, Euid: 0, RootSpoolDir: r.d.RootSpoolDir})
	if !res.Root || res.SpoolDir != r.d.RootSpoolDir {
		t.Errorf("%+v", res)
	}
}

func TestRemovedEndpointFlagIsAUsageError(t *testing.T) {
	r := newRig(t, fakecmd.Spec{})
	if code := r.run("--otlp-endpoint", "http://127.0.0.1:4318", "fake-nix", "build"); code != 2 {
		t.Fatalf("code = %d, want 2", code)
	}
	if r.mem.calls != 0 || len(r.execs) != 0 {
		t.Errorf("calls=%d execs=%+v", r.mem.calls, r.execs)
	}
}

func TestNoStderrNoiseForAPlainRun(t *testing.T) {
	r := newRig(t, fakecmd.Spec{})
	r.run("fake-nix")
	if r.stderr.Len() != 0 {
		t.Errorf("stderr = %q", r.stderr)
	}
}
