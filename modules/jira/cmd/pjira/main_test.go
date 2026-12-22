package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// TestRootCommandIsPjira pins the renamed tool identity: the cobra root's Use
// is "pjira" (not the upstream go-jira "jira"), so `pjira --help` shows pjira.
func TestRootCommandIsPjira(t *testing.T) {
	if use := NewRootCmd().Use; use != "pjira" {
		t.Errorf("root Use = %q, want %q", use, "pjira")
	}
}

// TestDefaultConfigPathUnderPjira pins the config-dir rename: the default config
// resolves under a "pjira" directory (BREAKING move from the old "jira" dir).
func TestDefaultConfigPathUnderPjira(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", "/xdg")
	if got, want := defaultConfigPath(), filepath.Join("/xdg", "pjira", "config.toml"); got != want {
		t.Errorf("defaultConfigPath() = %q, want %q", got, want)
	}
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv("HOME", "/home/u")
	if got, want := defaultConfigPath(), filepath.Join("/home/u", ".config", "pjira", "config.toml"); got != want {
		t.Errorf("defaultConfigPath() home fallback = %q, want %q", got, want)
	}
}

func runCLI(t *testing.T, baseURL string, args ...string) (string, error) {
	t.Helper()
	t.Setenv("JIRA_BASE_URL", baseURL)
	t.Setenv("JIRA_EMAIL", "u@x")
	t.Setenv("JIRA_API_TOKEN", "tok")
	cmd := NewRootCmd()
	var out bytes.Buffer
	cmd.SetOut(&out)
	cmd.SetArgs(args)
	err := cmd.Execute()
	return out.String(), err
}

func runCLIOutErr(t *testing.T, baseURL string, args ...string) (string, string, error) {
	t.Helper()
	t.Setenv("JIRA_BASE_URL", baseURL)
	t.Setenv("JIRA_EMAIL", "u@x")
	t.Setenv("JIRA_API_TOKEN", "tok")
	cmd := NewRootCmd()
	var out, errOut bytes.Buffer
	cmd.SetOut(&out)
	cmd.SetErr(&errOut)
	cmd.SetArgs(args)
	err := cmd.Execute()
	return out.String(), errOut.String(), err
}

// runCLIWithConfig runs the CLI against an EXPLICIT --config path, so a test can
// never read — or accidentally depend on — the operator's real
// $XDG_CONFIG_HOME/pjira/config.toml. Point cfgPath at an absent file to exercise
// the "no config file" case hermetically.
func runCLIWithConfig(t *testing.T, baseURL, cfgPath string, args ...string) (string, error) {
	t.Helper()
	return runCLI(t, baseURL, append(args, "--config", cfgPath)...)
}

// writeConfig writes a config TOML into a fresh temp dir and returns its path.
func writeConfig(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "config.toml")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func paginatedSearchServerCLI(t *testing.T) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		switch body["nextPageToken"] {
		case nil, "":
			_, _ = w.Write([]byte(`{"issues":[{"key":"ENG-1","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}],"nextPageToken":"p2"}`))
		case "p2":
			_, _ = w.Write([]byte(`{"issues":[{"key":"ENG-2","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}],"nextPageToken":"p3"}`))
		case "p3":
			_, _ = w.Write([]byte(`{"issues":[{"key":"ENG-3","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}],"isLast":true}`))
		default:
			t.Errorf("unexpected token %v", body["nextPageToken"])
			http.Error(w, "unexpected token", http.StatusBadRequest)
		}
	}))
}

// TestCLI_AuthStatus_ExitCodes proves auth-status now maps credential states to
// exit codes via a returned exitCodeError (testable, cobra teardown runs)
// instead of an in-RunE os.Exit (bead pg2-yfjm7).
func TestCLI_AuthStatus_ExitCodes(t *testing.T) {
	cases := []struct {
		status    int
		wantCode  int // 0 == expect a nil error (exit 0)
		wantState string
	}{
		{http.StatusOK, 0, "OK"},
		{http.StatusForbidden, 4, "FORBIDDEN"},
		{http.StatusUnauthorized, 5, "UNAUTHENTICATED"},
		{http.StatusInternalServerError, 1, "ERROR"},
	}
	for _, c := range cases {
		t.Run(c.wantState, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(c.status)
			}))
			defer srv.Close()
			out, err := runCLI(t, srv.URL, "auth-status")
			if !strings.Contains(out, c.wantState) {
				t.Errorf("stdout = %q, want state %q", out, c.wantState)
			}
			if c.wantCode == 0 {
				if err != nil {
					t.Errorf("want nil error (exit 0), got %v", err)
				}
				return
			}
			var ec exitCodeError
			if !errors.As(err, &ec) {
				t.Fatalf("want exitCodeError, got %T: %v", err, err)
			}
			if ec.code != c.wantCode {
				t.Errorf("exit code = %d, want %d", ec.code, c.wantCode)
			}
		})
	}
}

func TestCLI_Issue(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"key":"ENG-1","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "issue", "ENG-1")
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if got["key"] != "ENG-1" {
		t.Errorf("key = %v", got["key"])
	}
}

// TestCLI_IssueStatusCategoryAndParent pins the CLI's issue JSON: status_category
// and parent are emitted when Jira supplies them, and omitted when it does not.
func TestCLI_IssueStatusCategoryAndParent(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/ENG-2") {
			_, _ = w.Write([]byte(`{"key":"ENG-2","fields":{"summary":"S","status":{"name":"Open","statusCategory":{"key":"undefined"}},"issuetype":{"name":"Bug"},"labels":[]}}`))
			return
		}
		_, _ = w.Write([]byte(`{"key":"ENG-1","fields":{"summary":"S","status":{"name":"Done","statusCategory":{"key":"done"}},"issuetype":{"name":"Bug"},"labels":[],"parent":{"key":"ENG-100"}}}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "issue", "ENG-1")
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if got["status_category"] != "done" || got["parent"] != "ENG-100" {
		t.Errorf("status_category/parent = %v/%v", got["status_category"], got["parent"])
	}
	out, err = runCLI(t, srv.URL, "issue", "ENG-2")
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	got = nil
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	for _, k := range []string{"status_category", "parent"} {
		if _, ok := got[k]; ok {
			t.Errorf("expected %q omitted, got %v", k, got)
		}
	}
}

func TestCLI_Search(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"issues":[{"key":"ENG-1","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}],"isLast":true}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "search", "--jql", "project = ENG")
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	var got struct {
		Items     []map[string]any `json:"items"`
		Truncated bool             `json:"truncated"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if len(got.Items) != 1 || got.Truncated {
		t.Errorf("bad envelope: %+v", got)
	}
}

// TestCLI_Create pins the create subcommand's success envelope: exactly one
// JSON object with the mapped {key,url}.
func TestCLI_Create(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/rest/api/3/issue" || r.Method != http.MethodPost {
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"key":"ENG-100"}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "create", "--project", "ENG", "--type", "Bug", "--summary", "Fix it", "--description", "detail")
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if got["key"] != "ENG-100" {
		t.Errorf("key = %v", got["key"])
	}
	if got["url"] != srv.URL+"/browse/ENG-100" {
		t.Errorf("url = %v", got["url"])
	}
}

// TestCLI_Transition pins the transition subcommand's two-step request shape
// (GET then POST against .../transitions) and success envelope: exactly one
// JSON object with the mapped {key,to}.
func TestCLI_Transition(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/rest/api/3/issue/ENG-1/transitions" {
			t.Errorf("path = %s", r.URL.Path)
		}
		switch r.Method {
		case http.MethodGet:
			_, _ = w.Write([]byte(`{"transitions":[{"id":"31","to":{"name":"Done"}}]}`))
		case http.MethodPost:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "transition", "ENG-1", "Done")
	if err != nil {
		t.Fatalf("transition: %v", err)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if got["key"] != "ENG-1" || got["to"] != "Done" {
		t.Errorf("bad envelope: %+v", got)
	}
}

// TestCLI_Comment pins the comment subcommand's success envelope: exactly one
// JSON object with the mapped {key,id}.
func TestCLI_Comment(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/rest/api/3/issue/ENG-1/comment" || r.Method != http.MethodPost {
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"id":"10050"}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "comment", "ENG-1", "looks good")
	if err != nil {
		t.Fatalf("comment: %v", err)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if got["key"] != "ENG-1" || got["id"] != "10050" {
		t.Errorf("bad envelope: %+v", got)
	}
}

// TestCLI_CommentMissingArgs pins that a missing positional argument (KEY or
// BODY) is a usage error caught before any tenant call, writing no envelope.
func TestCLI_CommentMissingArgs(t *testing.T) {
	out, err := runCLI(t, "http://unused.invalid", "comment", "ENG-1")
	if err == nil {
		t.Fatal("want an error when the body argument is missing")
	}
	if out != "" {
		t.Errorf("no envelope must be written on usage error, got: %s", out)
	}
}

// TestCLI_TransitionMissingArgs pins that a missing positional argument (KEY
// or TO) is a usage error caught before any tenant call, writing no envelope.
func TestCLI_TransitionMissingArgs(t *testing.T) {
	out, err := runCLI(t, "http://unused.invalid", "transition", "ENG-1")
	if err == nil {
		t.Fatal("want an error when the target-state argument is missing")
	}
	if out != "" {
		t.Errorf("no envelope must be written on usage error, got: %s", out)
	}
}

// TestCLI_CreateMissingRequiredFlags pins that each required flag is checked
// before any tenant call and that a usage error writes no partial envelope.
func TestCLI_CreateMissingRequiredFlags(t *testing.T) {
	cases := []struct {
		name    string
		args    []string
		wantMsg string
	}{
		{"missing project", []string{"create", "--type", "Bug", "--summary", "S"}, "--project is required"},
		{"missing type", []string{"create", "--project", "ENG", "--summary", "S"}, "--type is required"},
		{"missing summary", []string{"create", "--project", "ENG", "--type", "Bug"}, "--summary is required"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			out, err := runCLI(t, "http://unused.invalid", c.args...)
			if err == nil {
				t.Fatal("want an error on a missing required flag")
			}
			if !strings.Contains(err.Error(), c.wantMsg) {
				t.Errorf("error = %v, want it to mention %q", err, c.wantMsg)
			}
			if out != "" {
				t.Errorf("no envelope must be written on usage error, got: %s", out)
			}
		})
	}
}

func TestCLI_SearchAll_aggregatesPages(t *testing.T) {
	srv := paginatedSearchServerCLI(t)
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "search", "--jql", "project = ENG", "--all")
	if err != nil {
		t.Fatalf("search --all: %v", err)
	}
	var got struct {
		Items     []map[string]any `json:"items"`
		Truncated bool             `json:"truncated"`
		Next      string           `json:"next_page_token"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if len(got.Items) != 3 || got.Truncated || got.Next != "" {
		t.Errorf("bad aggregated envelope: %+v", got)
	}
}

func TestCLI_SearchCursorEmitsNextToken(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"issues":[{"key":"ENG-1","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}],"nextPageToken":"p2"}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "search", "--jql", "project = ENG", "--cursor", "p1")
	if err != nil {
		t.Fatalf("search --cursor: %v", err)
	}
	var got struct {
		Truncated bool   `json:"truncated"`
		Next      string `json:"next_page_token"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if !got.Truncated || got.Next != "p2" {
		t.Errorf("cursor page must surface next_page_token=p2, truncated=true: %+v", got)
	}
}

func TestCLI_SearchCursorAndAllConflict(t *testing.T) {
	out, err := runCLI(t, "http://unused", "search", "--jql", "project = ENG", "--cursor", "p1", "--all")
	if err == nil {
		t.Fatal("want error when --cursor and --all are combined")
	}
	if out != "" {
		t.Errorf("no envelope must be written on usage error, got: %s", out)
	}
}

// TestCLI_AuthStatus_UnresolvableSecretReportsMissing pins the MISSING state and
// its exit code 3. Both rows matter, because the guard is
// `terr != nil || token == ""` and each row satisfies a DIFFERENT half: an absent
// token file fails with an error, whereas a blank one succeeds with an empty
// string. Either way the tenant must not be contacted — the fake server fails the
// test if it is.
func TestCLI_AuthStatus_UnresolvableSecretReportsMissing(t *testing.T) {
	cases := []struct {
		name string
		// write prepares any token file inside dir and returns the path of a
		// config TOML referencing it.
		write func(t *testing.T, dir string) string
	}{
		{
			name: "token file absent (Token returns an error)",
			write: func(t *testing.T, dir string) string {
				return writeConfig(t, "[secret]\nsource=\"file\"\npath=\""+filepath.Join(dir, "absent")+"\"\n")
			},
		},
		{
			name: "token file blank (Token succeeds with an empty token)",
			write: func(t *testing.T, dir string) string {
				p := filepath.Join(dir, "blank")
				if err := os.WriteFile(p, []byte("  \n\t\n"), 0o600); err != nil {
					t.Fatal(err)
				}
				return writeConfig(t, "[secret]\nsource=\"file\"\npath=\""+p+"\"\n")
			},
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cfgPath := c.write(t, t.TempDir())
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				t.Error("auth-status must not contact the tenant when the secret is unresolvable")
				w.WriteHeader(http.StatusOK)
			}))
			defer srv.Close()
			out, err := runCLIWithConfig(t, srv.URL, cfgPath, "auth-status")
			if !strings.Contains(out, "MISSING") {
				t.Errorf("stdout = %q, want MISSING", out)
			}
			var ec exitCodeError
			if !errors.As(err, &ec) {
				t.Fatalf("want exitCodeError, got %T: %v", err, err)
			}
			if ec.code != 3 {
				t.Errorf("exit code = %d, want 3", ec.code)
			}
		})
	}
}

type subcommand struct {
	name string
	args []string
}

// subcommands are the user-facing commands. Each resolves config and a
// secret through the SAME helpers, but each carries its OWN copy of the
// error-propagation plumbing, so a startup failure has to be pinned per command
// rather than once.
func subcommands() []subcommand {
	return []subcommand{
		{"issue", []string{"issue", "ENG-1"}},
		{"search", []string{"search", "--jql", "project = ENG"}},
		{"auth-status", []string{"auth-status"}},
		{"create", []string{"create", "--project", "ENG", "--type", "Bug", "--summary", "S"}},
		{"transition", []string{"transition", "ENG-1", "Done"}},
		{"comment", []string{"comment", "ENG-1", "hi"}},
		{"link-create", []string{"link-create", "ENG-1", "Blocks", "outward", "ENG-2"}},
		{"link-delete", []string{"link-delete", "10001"}},
		{"link-types", []string{"link-types"}},
	}
}

// assertStartupFailure requires each named subcommand (all of them when none are
// named) to abort with an error mentioning wantMsg and to write nothing to
// stdout. Asserting the MESSAGE, not merely a non-nil error, is what stops a
// swallowed diagnosis from being masked by a later unrelated failure such as an
// unreachable host.
func assertStartupFailure(t *testing.T, baseURL, cfgPath, wantMsg string, only ...string) {
	t.Helper()
	for _, sc := range subcommands() {
		if len(only) > 0 && !slices.Contains(only, sc.name) {
			continue
		}
		t.Run(sc.name, func(t *testing.T) {
			out, err := runCLIWithConfig(t, baseURL, cfgPath, sc.args...)
			if err == nil {
				t.Fatalf("want a startup failure mentioning %q, got success with stdout %q", wantMsg, out)
			}
			if !strings.Contains(err.Error(), wantMsg) {
				t.Errorf("error = %v, want it to mention %q", err, wantMsg)
			}
			if out != "" {
				t.Errorf("nothing may be written to stdout on a startup failure, got: %s", out)
			}
		})
	}
}

// TestCLI_SecretGuardErrorPropagates pins that a secret-source misconfiguration
// aborts the command and reaches the user, rather than being swallowed into a
// silent success or a request sent with an empty credential.
func TestCLI_SecretGuardErrorPropagates(t *testing.T) {
	cfgPath := writeConfig(t, "[secret]\nsource=\"file\"\n") // source=file, no path
	assertStartupFailure(t, "http://unused.invalid", cfgPath, "source=file requires path")
}

// TestCLI_MalformedConfigFilePropagates pins the LoadFile failure path: a config
// file that does not parse must abort the command, not degrade to a zero Config.
func TestCLI_MalformedConfigFilePropagates(t *testing.T) {
	cfgPath := writeConfig(t, "base_url = \"unterminated\n")
	assertStartupFailure(t, "http://unused.invalid", cfgPath, "toml")
}

// TestCLI_MissingBaseURLPropagates pins the other resolveConfig guard: with no
// config file and no JIRA_BASE_URL, every subcommand must say so.
func TestCLI_MissingBaseURLPropagates(t *testing.T) {
	absent := filepath.Join(t.TempDir(), "absent.toml")
	assertStartupFailure(t, "", absent, "base_url not configured")
}

// TestCLI_UnreadableTokenFilePropagates pins the Token()-STAGE failure, a
// different return site from the construction-stage one above: source=file with a
// path accepts the config and only fails when the token is actually read. issue
// and search must abort rather than proceed with no credential; auth-status is
// excluded because its contract for an unresolvable secret is MISSING + exit 3,
// pinned separately.
func TestCLI_UnreadableTokenFilePropagates(t *testing.T) {
	absentToken := filepath.Join(t.TempDir(), "absent")
	cfgPath := writeConfig(t, "[secret]\nsource=\"file\"\npath=\""+absentToken+"\"\n")
	assertStartupFailure(t, "http://unused.invalid", cfgPath, "read token file", "issue", "search", "create", "transition", "comment")
}

// TestCLI_TenantErrorPropagates pins the fetch-time error paths, which are
// separate return sites from the startup ones above: an upstream failure must
// abort the command rather than emit an empty-but-successful envelope that a
// downstream consumer would read as "no results".
func TestCLI_TenantErrorPropagates(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	absent := filepath.Join(t.TempDir(), "absent.toml")
	cases := []struct {
		name string
		args []string
	}{
		{"issue", []string{"issue", "ENG-1"}},
		{"search single page", []string{"search", "--jql", "project = ENG"}},
		{"search --all", []string{"search", "--jql", "project = ENG", "--all"}},
		{"create", []string{"create", "--project", "ENG", "--type", "Bug", "--summary", "S"}},
		{"transition", []string{"transition", "ENG-1", "Done"}},
		{"comment", []string{"comment", "ENG-1", "hi"}},
		{"link-create", []string{"link-create", "ENG-1", "Blocks", "outward", "ENG-2"}},
		{"link-delete", []string{"link-delete", "10001"}},
		{"link-types", []string{"link-types"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			out, err := runCLIWithConfig(t, srv.URL, absent, c.args...)
			if err == nil {
				t.Fatalf("an upstream failure must fail the command, got stdout %q", out)
			}
			if !strings.Contains(err.Error(), "status 500") {
				t.Errorf("error = %v, want it to mention the upstream status", err)
			}
			if out != "" {
				t.Errorf("nothing may be written to stdout when the fetch failed: %s", out)
			}
		})
	}
}

func TestCLI_SearchAll_capHitWarnsAndSucceeds(t *testing.T) {
	srv := paginatedSearchServerCLI(t)
	defer srv.Close()
	out, errOut, err := runCLIOutErr(t, srv.URL, "search", "--jql", "project = ENG", "--all", "--max-pages", "2")
	if err != nil {
		t.Fatalf("cap-hit must exit 0, got err: %v", err)
	}
	var got struct {
		Items     []map[string]any `json:"items"`
		Truncated bool             `json:"truncated"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	if len(got.Items) != 2 || !got.Truncated {
		t.Errorf("cap-hit envelope must be partial+truncated: %+v", got)
	}
	if !strings.Contains(errOut, "truncated") {
		t.Errorf("expected a stderr truncation warning, got: %q", errOut)
	}
}

// rateLimitLines returns the decoded JSON object of every stderr line that
// starts with the documented rate-limit prefix, in order.
func rateLimitLines(t *testing.T, stderr string) []map[string]any {
	t.Helper()
	var out []map[string]any
	for _, line := range strings.Split(stderr, "\n") {
		rest, ok := strings.CutPrefix(line, "pjira-ratelimit: ")
		if !ok {
			continue
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(rest), &m); err != nil {
			t.Fatalf("rate-limit line is not JSON: %v\n%q", err, line)
		}
		out = append(out, m)
	}
	return out
}

const rateLimitIssueBody = `{"key":"ENG-1","fields":{"summary":"S","status":{"name":"Open"},"issuetype":{"name":"Bug"},"labels":[]}}`

// TestCLI_RateLimitLine_200 pins the conveyance on a success: one stderr line,
// stdout byte-identical to a run against a tenant that sends no headers.
func TestCLI_RateLimitLine_200(t *testing.T) {
	sendHeaders := true
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if sendHeaders {
			w.Header().Set("X-RateLimit-Limit", "100")
			w.Header().Set("X-RateLimit-Remaining", "97")
			w.Header().Set("X-RateLimit-NearLimit", "false")
		}
		_, _ = w.Write([]byte(rateLimitIssueBody))
	}))
	defer srv.Close()

	out, errOut, err := runCLIOutErr(t, srv.URL, "issue", "ENG-1")
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	lines := rateLimitLines(t, errOut)
	if len(lines) != 1 {
		t.Fatalf("want exactly one rate-limit line, got %d in %q", len(lines), errOut)
	}
	want := map[string]any{"status": 200.0, "limit": 100.0, "remaining": 97.0, "near_limit": false}
	if len(lines[0]) != len(want) {
		t.Errorf("line = %v, want exactly %v", lines[0], want)
	}
	for k, v := range want {
		if lines[0][k] != v {
			t.Errorf("line[%q] = %v, want %v", k, lines[0][k], v)
		}
	}
	if strings.Contains(errOut, "tok") || strings.Contains(errOut, "u@x") {
		t.Errorf("stderr must carry no credential: %q", errOut)
	}

	sendHeaders = false
	baseOut, baseErr, err := runCLIOutErr(t, srv.URL, "issue", "ENG-1")
	if err != nil {
		t.Fatalf("issue (no headers): %v", err)
	}
	if out != baseOut {
		t.Errorf("stdout changed by rate-limit headers:\n%q\nvs\n%q", out, baseOut)
	}
	if len(rateLimitLines(t, baseErr)) != 0 || strings.Contains(baseErr, "pjira-ratelimit") {
		t.Errorf("a tenant sending no headers must yield no rate-limit line, got %q", baseErr)
	}
}

// TestCLI_RateLimitLine_429 pins the conveyance on a failure: the 429 still
// fails with its error, stdout stays empty, and the full header set is on stderr.
func TestCLI_RateLimitLine_429(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("X-RateLimit-Limit", "100")
		w.Header().Set("X-RateLimit-Remaining", "0")
		w.Header().Set("X-RateLimit-NearLimit", "true")
		w.Header().Set("Retry-After", "11")
		w.Header().Set("X-RateLimit-Reset", "2026-10-27T12:00:11Z")
		w.Header().Set("RateLimit-Reason", "jira-burst-based")
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()

	out, errOut, err := runCLIOutErr(t, srv.URL, "search", "--jql", "project = ENG")
	if err == nil || !strings.Contains(err.Error(), "429") {
		t.Fatalf("want a 429 error, got %v", err)
	}
	if out != "" {
		t.Errorf("stdout must stay empty on failure: %q", out)
	}
	lines := rateLimitLines(t, errOut)
	if len(lines) != 1 {
		t.Fatalf("want exactly one rate-limit line, got %d in %q", len(lines), errOut)
	}
	want := map[string]any{
		"status": 429.0, "limit": 100.0, "remaining": 0.0, "near_limit": true,
		"retry_after_seconds": 11.0, "reset": "2026-10-27T12:00:11Z", "reason": "jira-burst-based",
	}
	if len(lines[0]) != len(want) {
		t.Errorf("line = %v, want exactly %v", lines[0], want)
	}
	for k, v := range want {
		if lines[0][k] != v {
			t.Errorf("line[%q] = %v, want %v", k, lines[0][k], v)
		}
	}
}

// TestCLI_RateLimitLine_perResponse pins that a multi-request invocation emits
// one line per response, in order (the last line is the freshest reading).
func TestCLI_RateLimitLine_perResponse(t *testing.T) {
	n := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n++
		w.Header().Set("X-RateLimit-Remaining", map[int]string{1: "50", 2: "49"}[n])
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte(`{"transitions":[{"id":"31","to":{"name":"Done"}}]}`))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	_, errOut, err := runCLIOutErr(t, srv.URL, "transition", "ENG-1", "Done")
	if err != nil {
		t.Fatalf("transition: %v", err)
	}
	lines := rateLimitLines(t, errOut)
	if len(lines) != 2 || lines[0]["remaining"] != 50.0 || lines[1]["remaining"] != 49.0 {
		t.Errorf("want two ordered lines (50 then 49), got %v", lines)
	}
}

// TestCLI_RateLimitLine_authStatus pins that auth-status (which builds its own
// client) conveys the reading too, without disturbing its stdout state line.
func TestCLI_RateLimitLine_authStatus(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("X-RateLimit-Remaining", "88")
		_, _ = w.Write([]byte(`{}`))
	}))
	defer srv.Close()
	out, errOut, err := runCLIOutErr(t, srv.URL, "auth-status")
	if err != nil {
		t.Fatalf("auth-status: %v", err)
	}
	if strings.TrimSpace(out) != "OK" {
		t.Errorf("stdout = %q, want OK", out)
	}
	if lines := rateLimitLines(t, errOut); len(lines) != 1 || lines[0]["remaining"] != 88.0 {
		t.Errorf("lines = %v", lines)
	}
}

func TestParseLinkFlag(t *testing.T) {
	got, err := parseLinkFlag("Blocks:outward:ENG-2")
	if err != nil || got.Type != "Blocks" || got.Direction != "outward" || got.Other != "ENG-2" {
		t.Errorf("got %+v, %v", got, err)
	}
	got, err = parseLinkFlag("Odd: Type:inward:ENG-3")
	if err != nil || got.Type != "Odd: Type" || got.Direction != "inward" {
		t.Errorf("colon in type: got %+v, %v", got, err)
	}
	for _, bad := range []string{"", "Blocks", "Blocks:ENG-2", "Blocks:sideways:ENG-2", ":outward:ENG-2", "Blocks:outward:"} {
		if _, err := parseLinkFlag(bad); err == nil {
			t.Errorf("want error for %q", bad)
		}
	}
}

func TestCLI_IssueLinks(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"key":"ENG-1","fields":{"summary":"s","status":{"name":"Open"},"issuelinks":[{"id":"7","type":{"name":"Blocks","inward":"is blocked by","outward":"blocks"},"outwardIssue":{"key":"ENG-2"}}]}}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "issue", "ENG-1")
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Links []map[string]string `json:"links"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"id": "7", "type": "Blocks", "direction": "outward", "key": "ENG-2", "inward": "is blocked by", "outward": "blocks"}
	if len(got.Links) != 1 || !slices.Equal(mapPairs(got.Links[0]), mapPairs(want)) {
		t.Errorf("links = %v", got.Links)
	}
}

func mapPairs(m map[string]string) []string {
	var out []string
	for k, v := range m {
		out = append(out, k+"="+v)
	}
	slices.Sort(out)
	return out
}

func TestCLI_LinkCreateAndDelete(t *testing.T) {
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = append(seen, r.Method+" "+r.URL.Path)
		if r.Method == http.MethodPost {
			w.WriteHeader(http.StatusCreated)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "link-create", "ENG-1", "Blocks", "outward", "ENG-2")
	if err != nil || !strings.Contains(out, `"other": "ENG-2"`) {
		t.Fatalf("link-create: %v\n%s", err, out)
	}
	out, err = runCLI(t, srv.URL, "link-delete", "7")
	if err != nil || !strings.Contains(out, `"deleted": true`) {
		t.Fatalf("link-delete: %v\n%s", err, out)
	}
	if !slices.Equal(seen, []string{"POST /rest/api/3/issueLink", "DELETE /rest/api/3/issueLink/7"}) {
		t.Errorf("requests = %v", seen)
	}
	if _, err := runCLI(t, srv.URL, "link-create", "ENG-1", "Blocks", "outward"); err == nil {
		t.Error("link-create with missing arg must fail")
	}
}

// TestCLI_LinkTypes pins the command end to end: one GET, the documented
// {items:[{id,name,inward,outward}]} envelope sorted by name, and no positional
// arguments accepted.
func TestCLI_LinkTypes(t *testing.T) {
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = append(seen, r.Method+" "+r.URL.Path)
		_, _ = w.Write([]byte(`{"issueLinkTypes":[
			{"id":"2","name":"Relates","inward":"relates to","outward":"relates to"},
			{"id":"1","name":"Blocks","inward":"is blocked by","outward":"blocks"}]}`))
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "link-types")
	if err != nil {
		t.Fatalf("link-types: %v\n%s", err, out)
	}
	var got struct {
		Items []map[string]string `json:"items"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, out)
	}
	want := []map[string]string{
		{"id": "1", "name": "Blocks", "inward": "is blocked by", "outward": "blocks"},
		{"id": "2", "name": "Relates", "inward": "relates to", "outward": "relates to"},
	}
	if !reflect.DeepEqual(got.Items, want) {
		t.Errorf("items = %v, want %v", got.Items, want)
	}
	if !slices.Equal(seen, []string{"GET /rest/api/3/issueLinkType"}) {
		t.Errorf("requests = %v", seen)
	}
	if _, err := runCLI(t, srv.URL, "link-types", "extra"); err == nil {
		t.Error("link-types takes no arguments")
	}
}

func TestCLI_CreateWithLinks(t *testing.T) {
	var links int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusCreated)
		if r.URL.Path == "/rest/api/3/issue" {
			_, _ = w.Write([]byte(`{"key":"ENG-100"}`))
			return
		}
		links++
	}))
	defer srv.Close()
	out, err := runCLI(t, srv.URL, "create", "--project", "ENG", "--type", "Task", "--summary", "s",
		"--link", "Blocks:outward:ENG-2", "--link", "Relates:inward:ENG-3")
	if err != nil || links != 2 || !strings.Contains(out, `"links"`) {
		t.Fatalf("err=%v links=%d out=%s", err, links, out)
	}
	if _, err := runCLI(t, srv.URL, "create", "--project", "ENG", "--type", "Task", "--summary", "s", "--link", "bogus"); err == nil {
		t.Error("bad --link must fail before any request")
	}
}
