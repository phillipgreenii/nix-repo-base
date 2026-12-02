package scrapepath

import (
	"fmt"
	"sort"
	"strings"

	"golang.org/x/tools/go/ssa"
)

// state is a BFS node: a function reached with the first dynamic call site on
// the way (nil while the path is all static).
type state struct {
	fn  *ssa.Function
	dyn ssa.CallInstruction
}

type visit struct {
	st     state
	parent *visit
}

func (a *analysis) searchAll() {
	for _, r := range a.roots {
		a.search(r)
	}
}

func (a *analysis) fnName(fn *ssa.Function) string {
	s := fn.String()
	if a.modPath != "" {
		s = strings.ReplaceAll(s, a.modPath+"/", "")
	}
	return s
}

func (a *analysis) search(r *root) {
	start := &visit{st: state{fn: r.fn}}
	seen := map[state]bool{start.st: true}
	reported := map[string]bool{}
	queue := []*visit{start}
	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		edges, sinks := a.expand(cur.st.fn)
		for _, s := range sinks {
			dyn := cur.st.dyn
			if dyn == nil && !s.static {
				dyn = s.site
			}
			a.emit(r, cur, dyn, s.name, reported)
		}
		for _, e := range edges {
			dyn := cur.st.dyn
			if dyn == nil && e.dynamic {
				dyn = e.site
			}
			st := state{fn: e.callee, dyn: dyn}
			if seen[st] {
				continue
			}
			seen[st] = true
			queue = append(queue, &visit{st: st, parent: cur})
		}
	}
}

type edge struct {
	callee  *ssa.Function
	site    ssa.CallInstruction
	dynamic bool
}

type sinkHit struct {
	name   string
	site   ssa.CallInstruction
	static bool
}

// expand lists, in a deterministic order, the module-body callees of fn and
// the sinks it calls. A `go` statement contributes nothing.
func (a *analysis) expand(fn *ssa.Function) ([]edge, []sinkHit) {
	var edges []edge
	var sinks []sinkHit
	node := a.cg.Nodes[fn]
	bySite := map[ssa.CallInstruction][]*ssa.Function{}
	if node != nil {
		for _, e := range node.Out {
			if e.Callee != nil {
				bySite[e.Site] = append(bySite[e.Site], e.Callee.Func)
			}
		}
	}
	for _, b := range fn.Blocks {
		for _, ins := range b.Instrs {
			site, ok := ins.(ssa.CallInstruction)
			if !ok {
				continue
			}
			if _, isGo := ins.(*ssa.Go); isGo {
				continue
			}
			c := site.Common()
			static := c.StaticCallee() != nil
			if isRunnerCall(c) {
				sinks = append(sinks, sinkHit{name: cmdrunPath + ".Runner", site: site, static: false})
			}
			callees := bySite[site]
			if len(callees) == 0 && static {
				callees = []*ssa.Function{c.StaticCallee()}
			}
			sort.SliceStable(callees, func(i, j int) bool { return callees[i].String() < callees[j].String() })
			for _, callee := range callees {
				if name := sinkName(callee); name != "" {
					sinks = append(sinks, sinkHit{name: name, site: site, static: static})
					continue
				}
				if len(callee.Blocks) > 0 {
					edges = append(edges, edge{callee: callee, site: site, dynamic: !static})
					continue
				}
				if isLauncher(callee) {
					continue
				}
				for _, arg := range c.Args {
					for _, f := range a.resolve(arg, map[ssa.Value]bool{}) {
						if len(f.Blocks) > 0 {
							edges = append(edges, edge{callee: f, site: site, dynamic: true})
						}
					}
				}
			}
		}
	}
	return edges, sinks
}

func (a *analysis) emit(r *root, cur *visit, dyn ssa.CallInstruction, sink string, reported map[string]bool) {
	pos := r.pos
	key := "root"
	if dyn != nil && dyn.Pos().IsValid() {
		pos = dyn.Pos()
		key = fmt.Sprint(int(pos))
	}
	key += "|" + sink
	if reported[key] {
		return
	}
	reported[key] = true
	var path []string
	for v := cur; v != nil; v = v.parent {
		path = append([]string{a.fnName(v.st.fn)}, path...)
	}
	path = append(path, sink)
	file, line, col := a.posOf(pos)
	a.diags = append(a.diags, &pending{Diagnostic{
		File: file, Line: line, Col: col, Kind: KindSP1,
		Message: "scrapepath: " + strings.Join(path, " -> ") + " (" + DocAnchor + ")",
		Root:    path[0], Path: path, Sink: sink,
	}})
}
