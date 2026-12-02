// Command pg-go-vet runs whole-module checks that go vet cannot: today the
// scrapepath rule (nothing a metrics scrape runs may block).
//
//	pg-go-vet [-json] ./...
//
// It runs from a module root. Exit 0 means clean, 1 means findings and 2 a
// usage or load error (a type or load error is never a pass).
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/phillipgreenii/nix-repo-base/modules/pg-go-vet/scrapepath"
)

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }

func run(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pg-go-vet", flag.ContinueOnError)
	fs.SetOutput(stderr)
	asJSON := fs.Bool("json", false, "print the diagnostics as a JSON array")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() != 1 || fs.Arg(0) != "./..." {
		fmt.Fprintln(stderr, "usage: pg-go-vet [-json] ./...")
		return 2
	}
	diags, err := scrapepath.Run(scrapepath.Config{Patterns: []string{"./..."}})
	if err != nil {
		fmt.Fprintln(stderr, "pg-go-vet:", err)
		return 2
	}
	if *asJSON {
		if diags == nil {
			diags = []scrapepath.Diagnostic{}
		}
		enc := json.NewEncoder(stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(diags); err != nil {
			fmt.Fprintln(stderr, "pg-go-vet:", err)
			return 2
		}
	} else {
		for _, d := range diags {
			fmt.Fprintln(stdout, d)
		}
	}
	if len(diags) > 0 {
		return 1
	}
	return 0
}
