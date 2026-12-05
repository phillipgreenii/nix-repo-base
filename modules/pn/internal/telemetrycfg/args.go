package telemetrycfg

import "strings"

// ScanArgs extracts the telemetry-related global flags from a pn argv (without
// the program name) BEFORE cobra parses it. Telemetry has to be created before
// the command tree runs (so even a failing parse is covered by one Shutdown),
// which is earlier than cobra can hand us flag values.
//
// Recognised: --no-telemetry, --otel-spool-dir DIR / --otel-spool-dir=DIR,
// -v / --verbose. Scanning stops at a bare "--", and at the `nix` verb of
// `pn workspace nix`: that verb disables flag parsing and forwards everything
// after it to nix verbatim, where `-v` is nix's own flag. The cobra flags of
// the same names exist (so --help lists them and cobra does not reject them);
// this scanner is the single source of the VALUES.
func ScanArgs(args []string) Flags {
	var f Flags
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--":
			return f
		case a == "nix" && i > 0 && args[i-1] == "workspace":
			return f
		case a == "--no-telemetry":
			f.NoTelemetry = true
		case a == "-v" || a == "--verbose":
			f.Verbose = true
		case a == "--otel-spool-dir":
			if i+1 < len(args) {
				f.SpoolDir = args[i+1]
				i++
			}
		case strings.HasPrefix(a, "--otel-spool-dir="):
			f.SpoolDir = strings.TrimPrefix(a, "--otel-spool-dir=")
		}
	}
	return f
}
