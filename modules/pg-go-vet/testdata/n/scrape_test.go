package n

import (
	"testing"

	"github.com/phillipgreenii/x/scrapesnap/scrapetest"
)

func TestScrape(t *testing.T) { scrapetest.ScrapeNotBlocked(t, nil, "/metrics", nil) }

func TestBounded(t *testing.T) {}
