package scrapepath

import (
	"go/constant"
	"go/token"
	"go/types"
	"regexp"
	"sort"

	"golang.org/x/tools/go/ssa"
)

const (
	promPath = "github.com/prometheus/client_golang/prometheus"
	otelPath = "go.opentelemetry.io/otel/metric"
)

var metricsPattern = regexp.MustCompile(`^(GET )?/(.*/)?metrics$`)

// root is a function a metrics scrape runs.
type root struct {
	fn   *ssa.Function
	pos  token.Pos // where a root-only diagnostic is reported
	kind string
}

func (a *analysis) addRoot(fn *ssa.Function, pos token.Pos, kind string) {
	if fn == nil || len(fn.Blocks) == 0 || !pos.IsValid() || a.isGenerated(pos) {
		return
	}
	for _, r := range a.roots {
		if r.fn == fn && r.pos == pos {
			return
		}
	}
	a.roots = append(a.roots, &root{fn: fn, pos: pos, kind: kind})
}

func (a *analysis) findRoots() {
	a.findR1()
	for _, fn := range a.modFuncs {
		for _, b := range fn.Blocks {
			for _, ins := range b.Instrs {
				if call, ok := ins.(*ssa.Call); ok {
					a.rootsOfCall(call)
				}
			}
		}
	}
	sort.SliceStable(a.roots, func(i, j int) bool {
		if a.roots[i].pos != a.roots[j].pos {
			return a.roots[i].pos < a.roots[j].pos
		}
		return a.roots[i].fn.String() < a.roots[j].fn.String()
	})
}

// findR1 finds Collect(chan<- prometheus.Metric) methods on types with Describe.
func (a *analysis) findR1() {
	for _, p := range a.pkgs {
		scope := p.Types.Scope()
		for _, n := range scope.Names() {
			tn, ok := scope.Lookup(n).(*types.TypeName)
			if !ok || tn.IsAlias() {
				continue
			}
			if _, isIface := tn.Type().Underlying().(*types.Interface); isIface {
				continue
			}
			ms := a.prog.MethodSets.MethodSet(types.NewPointer(tn.Type()))
			collect := ms.Lookup(p.Types, "Collect")
			if collect == nil || ms.Lookup(p.Types, "Describe") == nil {
				continue
			}
			sig, _ := collect.Type().(*types.Signature)
			if sig == nil || sig.Params().Len() != 1 || !isMetricChan(sig.Params().At(0).Type()) {
				continue
			}
			fn := a.prog.MethodValue(collect)
			if fn != nil {
				a.addRoot(fn, fn.Pos(), "R1")
			}
		}
	}
}

func isMetricChan(t types.Type) bool {
	ch, ok := t.(*types.Chan)
	if !ok || ch.Dir() != types.SendOnly {
		return false
	}
	n, ok := ch.Elem().(*types.Named)
	return ok && n.Obj().Pkg() != nil && n.Obj().Pkg().Path() == promPath && n.Obj().Name() == "Metric"
}

// rootsOfCall adds the roots (R2-R4) a call registers.
func (a *analysis) rootsOfCall(call *ssa.Call) {
	c := call.Common()
	var full string
	if c.IsInvoke() {
		full = c.Method.FullName()
	} else if callee := c.StaticCallee(); callee != nil {
		if obj := funcObj(callee); obj != nil {
			full = obj.FullName()
		}
	}
	args := c.Args
	switch full {
	case promPath + ".NewGaugeFunc", promPath + ".NewCounterFunc", promPath + ".NewUntypedFunc":
		if len(args) > 0 {
			a.addAll(args[len(args)-1], call.Pos(), "R2")
		}
	case otelPath + ".WithInt64Callback", otelPath + ".WithFloat64Callback", "(" + otelPath + ".Meter).RegisterCallback":
		if len(args) > 0 {
			a.addAll(args[0], call.Pos(), "R3")
		}
	case "(*net/http.ServeMux).Handle", "(*net/http.ServeMux).HandleFunc", "net/http.Handle", "net/http.HandleFunc":
		if len(args) >= 2 {
			pat, ok := args[len(args)-2].(*ssa.Const)
			if ok && pat.Value != nil && pat.Value.Kind() == constant.String &&
				metricsPattern.MatchString(constant.StringVal(pat.Value)) {
				a.addAll(args[len(args)-1], call.Pos(), "R4")
			}
		}
	}
}

func (a *analysis) addAll(v ssa.Value, pos token.Pos, kind string) {
	for _, fn := range a.resolve(v, map[ssa.Value]bool{}) {
		a.addRoot(fn, pos, kind)
	}
}

// resolve finds the functions a function-valued (or http.Handler) value can
// hold, through func literals, func and method values, http.HandlerFunc(...),
// calls whose result is such a value, and a local assigned once.
func (a *analysis) resolve(v ssa.Value, seen map[ssa.Value]bool) []*ssa.Function {
	if v == nil || seen[v] {
		return nil
	}
	seen[v] = true
	switch v := v.(type) {
	case *ssa.Function:
		return []*ssa.Function{v}
	case *ssa.MakeClosure:
		return a.resolve(v.Fn, seen)
	case *ssa.ChangeType:
		return a.resolve(v.X, seen)
	case *ssa.MakeInterface:
		if _, isSig := v.X.Type().Underlying().(*types.Signature); isSig {
			return a.resolve(v.X, seen)
		}
		if sel := a.prog.MethodSets.MethodSet(v.X.Type()).Lookup(nil, "ServeHTTP"); sel != nil {
			if fn := a.prog.MethodValue(sel); fn != nil {
				return []*ssa.Function{fn}
			}
		}
	case *ssa.Phi:
		var out []*ssa.Function
		for _, e := range v.Edges {
			out = append(out, a.resolve(e, seen)...)
		}
		return out
	case *ssa.Call:
		callee := v.Common().StaticCallee()
		if callee == nil {
			return nil
		}
		var out []*ssa.Function
		for _, b := range callee.Blocks {
			if ret, ok := b.Instrs[len(b.Instrs)-1].(*ssa.Return); ok && len(ret.Results) > 0 {
				out = append(out, a.resolve(ret.Results[0], seen)...)
			}
		}
		return out
	case *ssa.UnOp:
		if v.Op != token.MUL {
			return nil
		}
		alloc, ok := v.X.(*ssa.Alloc)
		if !ok {
			return nil
		}
		var stored []ssa.Value
		for _, r := range *alloc.Referrers() {
			if st, ok := r.(*ssa.Store); ok && st.Addr == alloc {
				stored = append(stored, st.Val)
			}
		}
		if len(stored) == 1 {
			return a.resolve(stored[0], seen)
		}
	}
	return nil
}
