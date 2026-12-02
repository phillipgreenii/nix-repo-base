package i

import (
	"net/http"
	"time"
)

var ready = make(chan string)

func handler(w http.ResponseWriter, r *http.Request) {
	select {
	case s := <-ready:
		_, _ = w.Write([]byte(s))
	case <-time.After(time.Second):
		w.WriteHeader(http.StatusServiceUnavailable)
	}
}

func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.Handle("/metrics", http.HandlerFunc(handler))
	return m
}
