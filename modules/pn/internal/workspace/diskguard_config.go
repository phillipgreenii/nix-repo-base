package workspace

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/pelletier/go-toml/v2"
)

// RebuildConfigPath is ${XDG_CONFIG_HOME:-$HOME/.config}/pn/rebuild.toml, the
// runtime config the home module renders for the disk guard.
func RebuildConfigPath() string {
	base := os.Getenv("XDG_CONFIG_HOME")
	if base == "" {
		base = filepath.Join(os.Getenv("HOME"), ".config")
	}
	return filepath.Join(base, "pn", "rebuild.toml")
}

// storeConfigPrefix is where a config must resolve to be allowed to WEAKEN the
// guard; a test seam. A file the home module renders is a store path, one an
// agent writes under its own XDG_CONFIG_HOME is not.
var storeConfigPrefix = "/nix/store/"

type rebuildFile struct {
	DiskGuard struct {
		Mode                 *string `toml:"mode"`
		FloorGB              *int    `toml:"floor_gb"`
		GrowthAllowanceGB    *int    `toml:"growth_allowance_gb"`
		MaxGrowthAllowanceGB *int    `toml:"max_growth_allowance_gb"`
		Remedy               *string `toml:"remedy"`
	} `toml:"disk_guard"`
}

// LoadDiskGuardConfig reads the rebuild config at path. A missing file gives the
// built-in defaults. A malformed or invalid file, and a file outside the Nix
// store that would weaken the guard below the defaults, give the defaults plus
// ONE warning on warn.
func LoadDiskGuardConfig(path string, warn io.Writer) DiskGuardConfig {
	def := DefaultDiskGuardConfig()
	data, err := os.ReadFile(path)
	if err != nil {
		if !os.IsNotExist(err) {
			fmt.Fprintf(warn, "warning: cannot read %s (%v); using the default disk guard settings\n", path, err)
		}
		return def
	}
	var f rebuildFile
	if err := toml.Unmarshal(data, &f); err != nil {
		fmt.Fprintf(warn, "warning: %s is malformed (%v); using the default disk guard settings\n", path, err)
		return def
	}
	cfg := def
	g := f.DiskGuard
	if g.Mode != nil {
		cfg.Mode = *g.Mode
	}
	if g.FloorGB != nil {
		cfg.FloorGB = *g.FloorGB
	}
	if g.GrowthAllowanceGB != nil {
		cfg.GrowthAllowanceGB = *g.GrowthAllowanceGB
	}
	if g.MaxGrowthAllowanceGB != nil {
		cfg.MaxGrowthAllowanceGB = *g.MaxGrowthAllowanceGB
	}
	if g.Remedy != nil {
		cfg.Remedy = *g.Remedy
	}
	switch cfg.Mode {
	case DiskGuardRefuse, DiskGuardWarn, DiskGuardOff:
	default:
		fmt.Fprintf(warn, "warning: %s: disk_guard.mode %q is not refuse, warn or off; using the default disk guard settings\n", path, cfg.Mode)
		return def
	}
	if cfg.FloorGB < 0 || cfg.GrowthAllowanceGB < 0 || cfg.MaxGrowthAllowanceGB < 0 {
		fmt.Fprintf(warn, "warning: %s: disk guard sizes must not be negative; using the default disk guard settings\n", path)
		return def
	}
	weakens := cfg.Mode != DiskGuardRefuse || cfg.FloorGB < def.FloorGB ||
		cfg.GrowthAllowanceGB < def.GrowthAllowanceGB || cfg.MaxGrowthAllowanceGB < def.MaxGrowthAllowanceGB
	if weakens && !resolvesIntoStore(path) {
		fmt.Fprintf(warn, "warning: %s weakens the disk guard but is not a Nix store file (only the home module may do that); using the default disk guard settings\n", path)
		return def
	}
	return cfg
}

func resolvesIntoStore(path string) bool {
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return false
	}
	return strings.HasPrefix(real, storeConfigPrefix)
}
