//go:build integration

package q

import (
	"testing"

	"github.com/phillipgreenii/x/scrapesnap/scrapetest"
)

func TestScrape(t *testing.T) { scrapetest.ScrapeNotBlocked(t, nil, "/metrics", nil) }
