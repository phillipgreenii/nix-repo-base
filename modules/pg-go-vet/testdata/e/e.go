package e

import (
	"io/fs"
	"path/filepath"

	"github.com/prometheus/client_golang/prometheus"
)

func Register() {
	prometheus.NewGaugeFunc(prometheus.GaugeOpts{Name: "files"}, func() float64 {
		n := 0
		_ = filepath.WalkDir(".", func(p string, d fs.DirEntry, err error) error { n++; return nil })
		return float64(n)
	})
}
