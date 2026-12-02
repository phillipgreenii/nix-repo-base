// Package bad is a fixture: a /metrics handler whose body runs a subprocess,
// which pg-go-vet's scrapepath rule reports (SP1, plus SP2 for the missing
// scrape test).
package bad

import (
	"net/http"
	"os/exec"
)

func handler(w http.ResponseWriter, r *http.Request) {
	out, _ := exec.CommandContext(r.Context(), "git", "status").Output()
	_, _ = w.Write(out)
}

// Mux registers the blocking handler.
func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /metrics", handler)
	return m
}
