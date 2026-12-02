package scrapepath

import (
	"go/types"
	"strings"

	"golang.org/x/tools/go/ssa"
)

const (
	xPath        = "github.com/phillipgreenii/x"
	cmdrunPath   = xPath + "/cmdrun"
	gitclientPkg = xPath + "/gitclient"
	tmuxPkg      = xPath + "/tmux"
	lifecyclePkg = xPath + "/lifecycle"
	scrapetest   = xPath + "/scrapesnap/scrapetest"
)

var exactSinks = map[string]bool{
	"os/exec.Command":             true,
	"os/exec.CommandContext":      true,
	"os.StartProcess":             true,
	cmdrunPath + ".Exec":          true,
	"path/filepath.Walk":          true,
	"path/filepath.WalkDir":       true,
	"io/fs.WalkDir":               true,
	"time.Sleep":                  true,
	"syscall.Flock":               true,
	"golang.org/x/sys/unix.Flock": true,
	"net/http.Get":                true,
	"net/http.Head":               true,
	"net/http.Post":               true,
	"net/http.PostForm":           true,
}

// launchers start the function value they are given on another goroutine (or
// later), so the value does not count as called by the caller.
var launchers = map[string]bool{
	"time.AfterFunc":                                 true,
	"(*sync.WaitGroup).Go":                           true,
	"(*golang.org/x/sync/errgroup.Group).Go":         true,
	"(*golang.org/x/sync/singleflight.Group).DoChan": true,
}

// recvOf returns the package path and type name of a method's receiver.
func recvOf(obj *types.Func) (pkg, name string, ok bool) {
	sig, _ := obj.Type().(*types.Signature)
	if sig == nil || sig.Recv() == nil {
		return "", "", false
	}
	t := sig.Recv().Type()
	if p, isPtr := t.(*types.Pointer); isPtr {
		t = p.Elem()
	}
	n, isNamed := t.(*types.Named)
	if !isNamed || n.Obj().Pkg() == nil {
		return "", "", false
	}
	return n.Obj().Pkg().Path(), n.Obj().Name(), true
}

func funcObj(fn *ssa.Function) *types.Func {
	if fn == nil {
		return nil
	}
	obj, _ := fn.Object().(*types.Func)
	return obj
}

// sinkName returns the display name of fn when it is a slow sink, else "".
func sinkName(fn *ssa.Function) string {
	obj := funcObj(fn)
	if obj == nil || obj.Pkg() == nil {
		return ""
	}
	return sinkNameOf(obj)
}

func sinkNameOf(obj *types.Func) string {
	full := obj.FullName()
	if exactSinks[full] {
		return full
	}
	pkgPath := obj.Pkg().Path()
	name := obj.Name()
	if rp, rn, ok := recvOf(obj); ok {
		switch {
		case rp == "os/exec" && rn == "Cmd":
			switch name {
			case "Run", "Output", "CombinedOutput", "Start", "Wait":
				return full
			}
		case rp == "database/sql" && (rn == "DB" || rn == "Conn" || rn == "Tx" || rn == "Stmt"):
			for _, p := range []string{"Query", "Exec", "Prepare", "Begin", "Ping"} {
				if strings.HasPrefix(name, p) {
					return full
				}
			}
			if rn == "DB" && name == "Conn" {
				return full
			}
		case rp == "net/http" && rn == "Client":
			switch name {
			case "Do", "Get", "Head", "Post", "PostForm":
				return full
			}
		case rp == "net" && rn == "Dialer" && strings.HasPrefix(name, "Dial"):
			return full
		}
	} else if pkgPath == "net" && strings.HasPrefix(name, "Dial") {
		return full
	}
	if (pkgPath == gitclientPkg || pkgPath == tmuxPkg) && obj.Exported() {
		return full
	}
	return ""
}

// isLauncher reports whether callee starts its function arguments asynchronously.
func isLauncher(fn *ssa.Function) bool {
	obj := funcObj(fn)
	if obj == nil {
		return false
	}
	if launchers[obj.FullName()] {
		return true
	}
	if rp, rn, ok := recvOf(obj); ok && rp == lifecyclePkg && rn == "Group" {
		return true
	}
	return false
}

// isRunnerCall reports whether the call invokes a cmdrun.Runner value.
func isRunnerCall(c *ssa.CallCommon) bool {
	if c.IsInvoke() {
		return false
	}
	n, ok := c.Value.Type().(*types.Named)
	return ok && n.Obj().Pkg() != nil && n.Obj().Pkg().Path() == cmdrunPath && n.Obj().Name() == "Runner"
}
