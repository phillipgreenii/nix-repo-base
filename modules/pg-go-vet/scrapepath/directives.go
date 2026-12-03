package scrapepath

import (
	"go/ast"
	"go/build/constraint"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

const directivePrefix = "//scrapepath:"

var platformTags = map[string]bool{
	// GOOS
	"aix": true, "android": true, "darwin": true, "dragonfly": true, "freebsd": true, "hurd": true,
	"illumos": true, "ios": true, "js": true, "linux": true, "nacl": true, "netbsd": true,
	"openbsd": true, "plan9": true, "solaris": true, "wasip1": true, "windows": true, "zos": true,
	// GOARCH
	"386": true, "amd64": true, "amd64p32": true, "arm": true, "arm64": true, "arm64be": true,
	"armbe": true, "loong64": true, "mips": true, "mips64": true, "mips64le": true,
	"mips64p32": true, "mips64p32le": true, "mipsle": true, "ppc": true, "ppc64": true,
	"ppc64le": true, "riscv": true, "riscv64": true, "s390": true, "s390x": true, "sparc": true,
	"sparc64": true, "wasm": true,
	"unix": true,
}

// onlyPlatformTags reports whether e mentions only GOOS/GOARCH terms.
func onlyPlatformTags(e constraint.Expr) bool {
	switch e := e.(type) {
	case *constraint.TagExpr:
		return platformTags[e.Tag]
	case *constraint.NotExpr:
		return onlyPlatformTags(e.X)
	case *constraint.AndExpr:
		return onlyPlatformTags(e.X) && onlyPlatformTags(e.Y)
	case *constraint.OrExpr:
		return onlyPlatformTags(e.X) && onlyPlatformTags(e.Y)
	}
	return false
}

// untagged reports whether f has no build constraint, or one with only
// GOOS/GOARCH terms.
func untagged(f *ast.File) bool {
	for _, cg := range f.Comments {
		if cg.End() >= f.Package {
			break
		}
		for _, c := range cg.List {
			if !constraint.IsGoBuild(c.Text) {
				continue
			}
			e, err := constraint.Parse(c.Text)
			if err != nil || !onlyPlatformTags(e) {
				return false
			}
		}
	}
	return true
}

// dirTests is what the untagged test files of one directory declare.
type dirTests struct {
	tests      map[string]bool // top-level function names
	scrapetest bool            // some file calls ScrapeNotBlocked or CollectNotBlocked
}

func (a *analysis) testsIn(dir string) dirTests {
	if a.dirCache == nil {
		a.dirCache = map[string]dirTests{}
	}
	if t, ok := a.dirCache[dir]; ok {
		return t
	}
	t := dirTests{tests: map[string]bool{}}
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), "_test.go") {
			continue
		}
		f, err := parser.ParseFile(token.NewFileSet(), filepath.Join(dir, e.Name()), nil, parser.ParseComments)
		if err != nil || !untagged(f) {
			continue
		}
		for _, d := range f.Decls {
			if fd, ok := d.(*ast.FuncDecl); ok && fd.Recv == nil {
				t.tests[fd.Name.Name] = true
			}
		}
		if callsScrapetest(f) {
			t.scrapetest = true
		}
	}
	a.dirCache[dir] = t
	return t
}

// callsScrapetest reports whether f calls scrapetest.ScrapeNotBlocked or
// CollectNotBlocked, resolved through the file's import spec so a renamed
// import counts.
func callsScrapetest(f *ast.File) bool {
	local := ""
	for _, imp := range f.Imports {
		p, _ := strconv.Unquote(imp.Path.Value)
		if p != scrapetest {
			continue
		}
		local = "scrapetest"
		if imp.Name != nil {
			local = imp.Name.Name
		}
	}
	if local == "" || local == "_" || local == "." {
		return false
	}
	found := false
	ast.Inspect(f, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return !found
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok {
			return !found
		}
		id, ok := sel.X.(*ast.Ident)
		if ok && id.Name == local && (sel.Sel.Name == "ScrapeNotBlocked" || sel.Sel.Name == "CollectNotBlocked") {
			found = true
		}
		return !found
	})
	return found
}

// checkSP2 reports each directory holding a root without an untagged
// scrapetest call, once, at its first root.
func (a *analysis) checkSP2() {
	first := map[string]*root{}
	var dirs []string
	for _, r := range a.roots {
		p := a.prog.Fset.Position(r.pos)
		dir := filepath.Dir(p.Filename)
		if cur, ok := first[dir]; !ok {
			first[dir] = r
			dirs = append(dirs, dir)
		} else if before(a.prog.Fset.Position(r.pos), a.prog.Fset.Position(cur.pos)) {
			first[dir] = r
		}
	}
	sort.Strings(dirs)
	for _, dir := range dirs {
		if a.testsIn(dir).scrapetest {
			continue
		}
		r := first[dir]
		file, line, col := a.posOf(r.pos)
		rel := a.relFile(dir)
		a.diags = append(a.diags, &pending{Diagnostic{
			File: file, Line: line, Col: col, Kind: KindSP2,
			Message: "scrapepath: directory " + rel + " holds a metrics root but no untagged _test.go file calls" +
				" scrapetest.ScrapeNotBlocked or scrapetest.CollectNotBlocked (" + DocAnchor + ")",
		}})
	}
}

func before(x, y token.Position) bool {
	if x.Filename != y.Filename {
		return x.Filename < y.Filename
	}
	return x.Offset < y.Offset
}

type directive struct {
	file    string
	line    int
	col     int
	kind    string
	invalid string
	used    bool
}

func (a *analysis) collectDirectives() []*directive {
	var out []*directive
	for _, p := range a.pkgs {
		for _, f := range p.Syntax {
			for _, cg := range f.Comments {
				for _, c := range cg.List {
					if !strings.HasPrefix(c.Text, directivePrefix) {
						continue
					}
					body := strings.TrimPrefix(c.Text, directivePrefix)
					kind, rest, _ := strings.Cut(body, " ")
					if kind != "bounded" && kind != "offpath" {
						continue
					}
					pos := a.prog.Fset.Position(c.Pos())
					d := &directive{file: a.relFile(pos.Filename), line: pos.Line, col: pos.Column, kind: kind}
					d.invalid = a.validate(filepath.Dir(pos.Filename), kind, rest)
					out = append(out, d)
				}
			}
		}
	}
	return out
}

// validate returns why a directive's text is invalid, or "".
func (a *analysis) validate(dir, kind, rest string) string {
	if kind == "bounded" {
		return "bounded is no longer accepted: collection work MUST NOT run on the scrape path, " +
			"serve a snapshot a background pass built (use offpath only when just a background builder runs the root)"
	}
	fields := strings.Fields(rest)
	if len(fields) == 0 || !strings.HasPrefix(fields[0], "test=") || len(fields[0]) == len("test=") {
		return "missing test=<TestName>"
	}
	name := strings.TrimPrefix(fields[0], "test=")
	if len(fields) < 2 {
		return "missing reason"
	}
	if !a.testsIn(dir).tests[name] {
		return "test " + name + " is not defined in an untagged _test.go file in this directory"
	}
	return ""
}

// applyDirectives drops the SP1 diagnostics a valid directive covers and adds
// diagnostics for invalid and unused directives.
func (a *analysis) applyDirectives() {
	dirs := a.collectDirectives()
	kept := a.diags[:0]
	for _, d := range a.diags {
		suppressed := false
		if d.Kind == KindSP1 {
			for _, dr := range dirs {
				if dr.invalid == "" && dr.file == d.File && (dr.line == d.Line || dr.line == d.Line-1) {
					dr.used = true
					suppressed = true
				}
			}
		}
		if !suppressed {
			kept = append(kept, d)
		}
	}
	a.diags = kept
	for _, dr := range dirs {
		switch {
		case dr.invalid != "":
			a.diags = append(a.diags, &pending{Diagnostic{
				File: dr.file, Line: dr.line, Col: dr.col, Kind: KindDirective,
				Message: "scrapepath: invalid //scrapepath:" + dr.kind + " directive: " + dr.invalid + " (" + DocAnchor + ")",
			}})
		case !dr.used:
			a.diags = append(a.diags, &pending{Diagnostic{
				File: dr.file, Line: dr.line, Col: dr.col, Kind: KindDirective,
				Message: "scrapepath: unused //scrapepath:" + dr.kind + " directive: no diagnostic on this line or the next (" + DocAnchor + ")",
			}})
		}
	}
}
