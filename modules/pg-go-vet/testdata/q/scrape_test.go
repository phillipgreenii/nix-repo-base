package q_test

import (
	"testing"

	st "github.com/phillipgreenii/x/scrapesnap/scrapetest"
)

func TestScrape(t *testing.T) { st.CollectNotBlocked(t, nil, nil) }
