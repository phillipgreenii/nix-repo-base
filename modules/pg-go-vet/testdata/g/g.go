package g

import (
	"net/http"
	"os/exec"
	"sync/atomic"
)

var snapshot atomic.Pointer[string]

// build is the background builder: only the holder reads its result.
func build() {
	_ = exec.Command("git", "status").Run()
	s := "ok"
	snapshot.Store(&s)
}

func handler(w http.ResponseWriter, r *http.Request) {
	if s := snapshot.Load(); s != nil {
		_, _ = w.Write([]byte(*s))
	}
}

func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /metrics", handler)
	return m
}

func Build() { build() }
