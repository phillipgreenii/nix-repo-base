// Package clean is a fixture: the /metrics handler only reads a snapshot a
// background builder stored, so the scrape never blocks.
package clean

import (
	"context"
	"net/http"
	"os/exec"
	"sync/atomic"
)

var snapshot atomic.Pointer[string]

// build is the background builder: only the holder reads its result.
func build() {
	_ = exec.CommandContext(context.Background(), "git", "status").Run()
	s := "ok"
	snapshot.Store(&s)
}

func handler(w http.ResponseWriter, r *http.Request) {
	if s := snapshot.Load(); s != nil {
		_, _ = w.Write([]byte(*s))
	}
}

// Mux registers the snapshot-reading handler.
func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /metrics", handler)
	return m
}

// Build refreshes the snapshot.
func Build() { build() }
