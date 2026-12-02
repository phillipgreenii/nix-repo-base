// Package scrapetest is a stub of github.com/phillipgreenii/x/scrapesnap/scrapetest.
package scrapetest

import (
	"context"
	"net/http"
	"testing"
)

type Gate struct{}

type Option func()

func ScrapeNotBlocked(t testing.TB, h http.Handler, path string, g *Gate, opts ...Option) {}

func CollectNotBlocked(t testing.TB, collect func(context.Context) ([]string, error), g *Gate, opts ...Option) {
}
