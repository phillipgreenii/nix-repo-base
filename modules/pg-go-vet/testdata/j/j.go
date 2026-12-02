package j

import (
	"net/http"
)

func handler(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte("ok")) }

func Mux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("/metrics", handler)
	return m
}
