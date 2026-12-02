package scrapepath

import (
	"errors"
	"fmt"
	"go/ast"
	"go/token"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"golang.org/x/tools/go/callgraph"
	"golang.org/x/tools/go/callgraph/cha"
	"golang.org/x/tools/go/callgraph/vta"
	"golang.org/x/tools/go/packages"
	"golang.org/x/tools/go/ssa"
	"golang.org/x/tools/go/ssa/ssautil"
)

// DocAnchor ends every message.
const DocAnchor = "docs/go-daemons.md#metrics-path-requirements"

// Diagnostic kinds.
const (
	KindSP1       = "sp1"
	KindSP2       = "sp2"
	KindDirective = "directive"
)

// Diagnostic is one finding.
type Diagnostic struct {
	File    string   `json:"file"`
	Line    int      `json:"line"`
	Col     int      `json:"col"`
	Kind    string   `json:"kind"`
	Message string   `json:"message"`
	Root    string   `json:"root,omitempty"`
	Path    []string `json:"path,omitempty"`
	Sink    string   `json:"sink,omitempty"`
}

// String is the text form: "file:line:col: message".
func (d Diagnostic) String() string {
	return fmt.Sprintf("%s:%d:%d: %s", d.File, d.Line, d.Col, d.Message)
}

// LoadError reports a package load or type error: never a pass.
type LoadError struct{ Msgs []string }

func (e *LoadError) Error() string { return "load error: " + strings.Join(e.Msgs, "; ") }

// Config selects what to analyze.
type Config struct {
	// Dir is the module root ("" means the current directory).
	Dir string
	// Env is appended to the process environment for go/packages.
	Env []string
	// Patterns defaults to "./...".
	Patterns []string
}

// Run analyzes the module and returns its diagnostics in deterministic order.
func Run(cfg Config) ([]Diagnostic, error) {
	dir := cfg.Dir
	if dir == "" {
		dir = "."
	}
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	patterns := cfg.Patterns
	if len(patterns) == 0 {
		patterns = []string{"./..."}
	}
	pcfg := &packages.Config{
		Mode: packages.NeedName | packages.NeedFiles | packages.NeedImports | packages.NeedTypes |
			packages.NeedTypesInfo | packages.NeedSyntax | packages.NeedModule | packages.NeedTypesSizes,
		Dir:        absDir,
		Env:        append(os.Environ(), cfg.Env...),
		Tests:      false,
		BuildFlags: []string{"-p=2"},
	}
	pkgs, err := packages.Load(pcfg, patterns...)
	if err != nil {
		return nil, &LoadError{Msgs: []string{err.Error()}}
	}
	if len(pkgs) == 0 {
		return nil, &LoadError{Msgs: []string{"no packages matched " + strings.Join(patterns, " ")}}
	}
	var msgs []string
	for _, p := range pkgs {
		for _, e := range p.Errors {
			msgs = append(msgs, e.Error())
		}
		if len(p.Errors) == 0 && p.IllTyped {
			msgs = append(msgs, p.PkgPath+": package has type errors")
		}
	}
	if len(msgs) > 0 {
		sort.Strings(msgs)
		return nil, &LoadError{Msgs: msgs}
	}

	a := newAnalysis(absDir, pkgs)
	a.build()
	a.findRoots()
	a.searchAll()
	a.checkSP2()
	a.applyDirectives()
	return a.finish(), nil
}

// analysis holds the state of one run.
type analysis struct {
	dir       string
	pkgs      []*packages.Package
	prog      *ssa.Program
	cg        *callgraph.Graph
	modFuncs  []*ssa.Function
	modPkgs   map[*ssa.Package]*packages.Package
	modPath   string
	generated map[string]bool
	dirCache  map[string]dirTests

	roots []*root
	diags []*pending
	errs  []error
}

// pending is a diagnostic before directive processing.
type pending struct {
	Diagnostic
}

func newAnalysis(dir string, pkgs []*packages.Package) *analysis {
	a := &analysis{dir: dir, pkgs: pkgs, modPkgs: map[*ssa.Package]*packages.Package{}, generated: map[string]bool{}}
	for _, p := range pkgs {
		if p.Module != nil && a.modPath == "" {
			a.modPath = p.Module.Path
		}
		for _, f := range p.Syntax {
			if ast.IsGenerated(f) {
				a.generated[p.Fset.File(f.Pos()).Name()] = true
			}
		}
	}
	return a
}

func (a *analysis) build() {
	prog, ssaPkgs := ssautil.Packages(a.pkgs, ssa.InstantiateGenerics)
	prog.Build()
	a.prog = prog
	for i, sp := range ssaPkgs {
		if sp != nil {
			a.modPkgs[sp] = a.pkgs[i]
		}
	}
	funcs := map[*ssa.Function]bool{}
	for fn := range ssautil.AllFunctions(prog) {
		if len(fn.Blocks) == 0 {
			continue
		}
		funcs[fn] = true
		if fn.Synthetic == "" && fn.Pkg != nil && a.modPkgs[fn.Pkg] != nil {
			a.modFuncs = append(a.modFuncs, fn)
		}
	}
	sort.Slice(a.modFuncs, func(i, j int) bool {
		return a.modFuncs[i].String() < a.modFuncs[j].String() ||
			(a.modFuncs[i].String() == a.modFuncs[j].String() && a.modFuncs[i].Pos() < a.modFuncs[j].Pos())
	})
	a.cg = vta.CallGraph(funcs, cha.CallGraph(prog))
}

// posOf converts a token.Pos to a module-relative file, line and column.
func (a *analysis) posOf(pos token.Pos) (string, int, int) {
	p := a.prog.Fset.Position(pos)
	return a.relFile(p.Filename), p.Line, p.Column
}

func (a *analysis) relFile(name string) string {
	if rel, err := filepath.Rel(a.dir, name); err == nil && !strings.HasPrefix(rel, "..") {
		return filepath.ToSlash(rel)
	}
	return filepath.ToSlash(name)
}

func (a *analysis) isGenerated(pos token.Pos) bool {
	return a.generated[a.prog.Fset.Position(pos).Filename]
}

func (a *analysis) finish() []Diagnostic {
	out := make([]Diagnostic, 0, len(a.diags))
	for _, d := range a.diags {
		out = append(out, d.Diagnostic)
	}
	sort.SliceStable(out, func(i, j int) bool {
		x, y := out[i], out[j]
		if x.File != y.File {
			return x.File < y.File
		}
		if x.Line != y.Line {
			return x.Line < y.Line
		}
		if x.Col != y.Col {
			return x.Col < y.Col
		}
		return x.Message < y.Message
	})
	return out
}

// IsLoadError reports whether err is a *LoadError.
func IsLoadError(err error) bool {
	var le *LoadError
	return errors.As(err, &le)
}
