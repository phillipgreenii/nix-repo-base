// internal/workspace/doctor_refrev.go
package workspace

import (
	"context"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/phillipgreenii/nix-repo-base/modules/pn/internal/exec"
)

// resolveRefRevs computes the reference rev for each configured repo.
//
//	primary  : remote default-branch HEAD via `git ls-remote <url> refs/heads/<branch>`,
//	           plus a best-effort `git fetch <remote>` (remote resolved via the
//	           push-convention chain) so fastForwardIfBehind can run.
//	           offline or unresolvable remote -> skipped[repo]=true, with the
//	           user-visible message in skipMsg[repo] (absent for offline, so the
//	           plain "remote comparison skipped" text is used).
//	worktree : the member checkout's committed HEAD (captureHead); never skipped.
func (ws *Workspace) resolveRefRevs(ctx context.Context, mode string, offline bool) (map[string]string, map[string]bool, map[string]string) {
	refRev := make(map[string]string, len(ws.config.Repos))
	skipped := make(map[string]bool)
	skipMsg := make(map[string]string)

	for name, rc := range ws.config.Repos {
		dir := filepath.Join(ws.root, name)
		if mode == "worktree" {
			if !dirExists(dir) {
				continue
			}
			if sha, err := captureHead(ctx, ws.runner, dir); err == nil {
				refRev[name] = sha
			}
			continue
		}
		// primary
		if offline {
			skipped[name] = true
			continue
		}
		// displayURL may return a Nix flake-ref shorthand (github:owner/repo),
		// which `git ls-remote` cannot resolve; translate it the same way
		// cloneURLAndBranch does before handing it to git.
		url := flakeURLToHTTPS(displayURL(rc))
		branch := rc.Branch
		if branch == "" {
			branch = "main"
		}
		sha, cause := ws.lsRemoteHead(ctx, url, branch)
		if sha == "" {
			skipped[name] = true
			if cause != "" {
				skipMsg[name] = "remote comparison skipped: " + cause
			} else {
				skipMsg[name] = "remote rev unresolved (no upstream?)"
			}
			continue
		}
		refRev[name] = sha
		// Best-effort fetch so <remote>/<branch> exists locally for the
		// fast-forward-pull fix (the behind case needs the remote ref object).
		//
		// Two-source note: refRev[name] above is a LIVE `git ls-remote` head; this
		// fetch is a SEPARATE, best-effort operation whose error is intentionally
		// discarded (offline/transient). Because the source of truth for
		// branch-synced CLASSIFICATION is refRev[name] (not the fetched tracking
		// ref — see branchSyncedFinding), a stale/failed fetch here cannot cause a
		// misclassification; at worst the fast-forward-pull fix has no local ref to
		// merge and fails safely (surfacing as fix-failed). The fetch uses the same
		// resolved canonical remote the fix/push will use, not a hardcoded "origin".
		if dirExists(dir) {
			remote := ws.resolveBranchRemote(ctx, dir, branch)
			_, _ = ws.runner.Run(ctx, "git", []string{"-C", dir, "fetch", "-q", remote, branch}, exec.RunOptions{})
		}
	}
	return refRev, skipped, skipMsg
}

// maxCauseLen bounds the git error line shown in a Skipped finding.
const maxCauseLen = 160

// urlUserInfo matches the user[:password]@ part of a scheme://... URL.
var urlUserInfo = regexp.MustCompile(`([A-Za-z][A-Za-z0-9+.-]*://)[^/\s@]*@`)

// redactURLCredentials removes user info (https://user:token@host/...) from
// every URL in s.
func redactURLCredentials(s string) string {
	return urlUserInfo.ReplaceAllString(s, "${1}")
}

// causeLine reduces git's stderr to its first non-empty line, with URL
// credentials removed, truncated to maxCauseLen. fallback is used when stderr
// has no text.
func causeLine(stderr, fallback string) string {
	text := stderr
	if strings.TrimSpace(text) == "" {
		text = fallback
	}
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		line = redactURLCredentials(line)
		if r := []rune(line); len(r) > maxCauseLen {
			line = string(r[:maxCauseLen]) + "..."
		}
		return line
	}
	return "git ls-remote failed"
}

// lsRemoteHead returns the sha that refs/heads/<branch> points to at url.
// Three outcomes: sha != "" (found); sha == "" and cause == "" (git succeeded
// but the branch is missing, or url is empty); sha == "" and cause != "" (git
// failed; cause is the cleaned first line of its stderr).
func (ws *Workspace) lsRemoteHead(ctx context.Context, url, branch string) (sha, cause string) {
	if url == "" {
		return "", ""
	}
	res, err := ws.runner.Run(ctx, "git",
		[]string{"ls-remote", url, "refs/heads/" + branch}, exec.RunOptions{})
	if err != nil {
		return "", causeLine(string(res.Stderr), err.Error())
	}
	line := strings.TrimSpace(string(res.Stdout))
	if line == "" {
		return "", ""
	}
	return strings.Fields(line)[0], ""
}
