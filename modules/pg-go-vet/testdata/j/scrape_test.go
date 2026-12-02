package j

import (
	"os/exec"
	"testing"
	"time"

	"github.com/phillipgreenii/x/scrapesnap/scrapetest"
)

func TestScrape(t *testing.T) {
	_ = exec.Command("true").Run()
	time.Sleep(time.Millisecond)
	scrapetest.ScrapeNotBlocked(t, nil, "/metrics", nil)
}
