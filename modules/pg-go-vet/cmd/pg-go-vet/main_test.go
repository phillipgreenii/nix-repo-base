package main

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
)

// runIn runs the command from a fixture module root with the offline env.
func runIn(t *testing.T, fixture string, args ...string) (int, string, string) {
	t.Helper()
	t.Setenv("GOFLAGS", "-mod=mod")
	t.Setenv("GOPROXY", "off")
	t.Setenv("GOWORK", "off")
	t.Setenv("GOTOOLCHAIN", "local")
	t.Chdir(filepath.Join("..", "..", "testdata", fixture))
	var out, errb bytes.Buffer
	code := run(args, &out, &errb)
	return code, out.String(), errb.String()
}

func TestExitCodes(t *testing.T) {
	if code, out, _ := runIn(t, "k", "./..."); code != 0 || out != "" {
		t.Errorf("clean module: code=%d out=%q", code, out)
	}
	code, out, _ := runIn(t, "e", "./...")
	if code != 1 || !strings.Contains(out, "scrapepath: ") || !strings.Contains(out, "(docs/go-daemons.md#metrics-path-requirements)") {
		t.Errorf("findings: code=%d out=%q", code, out)
	}
	if code, _, errb := runIn(t, "bad", "./..."); code != 2 || !strings.Contains(errb, "load error") {
		t.Errorf("load error: code=%d stderr=%q", code, errb)
	}
	for _, args := range [][]string{nil, {"./pkg"}, {"./...", "extra"}, {"-nope", "./..."}} {
		if code, _, _ := runIn(t, "k", args...); code != 2 {
			t.Errorf("usage %v: code=%d, want 2", args, code)
		}
	}
}

func TestJSON(t *testing.T) {
	code, out, _ := runIn(t, "e", "-json", "./...")
	if code != 1 {
		t.Fatalf("code=%d", code)
	}
	var got []map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil || len(got) != 1 {
		t.Fatalf("json: %v %q", err, out)
	}
	if got[0]["kind"] != "sp1" || got[0]["file"] != "e.go" || got[0]["sink"] != "path/filepath.WalkDir" {
		t.Errorf("fields: %v", got[0])
	}
	if code, out, _ := runIn(t, "k", "-json", "./..."); code != 0 || strings.TrimSpace(out) != "[]" {
		t.Errorf("clean json: code=%d out=%q", code, out)
	}
}
