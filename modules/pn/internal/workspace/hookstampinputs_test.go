package workspace

import (
	"path/filepath"
	"reflect"
	"testing"
)

func TestHookStampInputs(t *testing.T) {
	t.Parallel()
	defaults := []string{"flake.lock", "flake.nix"}
	cases := []struct {
		name string
		meta string // empty: no meta.json
		want []string
	}{
		{"no meta.json", "", defaults},
		{"unparsable meta.json", "{", defaults},
		{"old bundle without stampInputs", `{"stampPaths":["a"]}`, []string{"flake.lock", "flake.nix", "a"}},
		{"empty stampInputs keeps the default", `{"stampInputs":[],"stampPaths":[]}`, defaults},
		{"stampInputs replaces flake.nix", `{"stampInputs":["flake.lock","hooks.nix"],"stampPaths":["a"]}`, []string{"flake.lock", "hooks.nix", "a"}},
		{"stampInputs that is not an array keeps the default and stampPaths", `{"stampInputs":"flake.nix","stampPaths":["a"]}`, []string{"flake.lock", "flake.nix", "a"}},
		{"empty strings are dropped", `{"stampInputs":[""],"stampPaths":["","a"]}`, []string{"flake.lock", "flake.nix", "a"}},
		{"malformed stampPaths keeps stampInputs", `{"stampInputs":["flake.lock","hooks.nix"],"stampPaths":"x"}`, []string{"flake.lock", "hooks.nix"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			bundle := t.TempDir()
			if tc.meta != "" {
				writeFile(t, filepath.Join(bundle, "meta.json"), tc.meta)
			}
			if got := hookStampInputs(bundle); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("hookStampInputs = %v, want %v", got, tc.want)
			}
		})
	}
}
