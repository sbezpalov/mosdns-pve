package store

import (
	"strings"
	"testing"
)

func TestSharedAddressIsNotSilentlyRewritten(t *testing.T) {
	const config = `plugins:
  - tag: forward_local
    type: forward
    args:
      upstreams:
        - tag: first
          addr: &shared 192.0.2.1
        - tag: second
          addr: *shared
`
	data := []byte(config)
	if _, err := ReadUpstreams(data, map[string]string{"forward_local": "local"}); err == nil || !strings.Contains(err.Error(), "строка 9") {
		t.Errorf("missing alias location: %v", err)
	}
	for _, action := range []string{"update", "delete"} {
		out, err := MutateUpstream(data, "local", action, "first", "192.0.2.3", "")
		if err == nil || len(out) != 0 {
			t.Errorf("%s accepted for shared anchor: %s", action, out)
		}
	}
}

func TestMutationRequiresUnambiguousYAML(t *testing.T) {
	const config = "plugins:\n  - tag: forward_local\n    type: forward\n    args:\n      upstreams:\n        - tag: first\n          addr: 192.0.2.1\n"
	for name, data := range map[string]string{
		"second document":  config + "---\nother: retained\n",
		"broken document":  config + "---\nother: [\n",
		"duplicate root":   config + "plugins: []\n",
		"duplicate nested": config + "          'addr': 192.0.2.2\n",
		"complex key":      config + "? [one, two]\n: value\n",
		"merge":            config + "<<: {other: inherited}\n",
	} {
		t.Run(name, func(t *testing.T) {
			out, err := MutateUpstream([]byte(data), "local", "update", "first", "192.0.2.3", "")
			if err == nil || len(out) != 0 {
				t.Fatal("rewrote ambiguous YAML")
			}
			if name == "duplicate nested" && !strings.Contains(err.Error(), "7 и 8") {
				t.Fatalf("missing duplicate key locations: %v", err)
			}
		})
	}
	out, err := MutateUpstream([]byte("---\n"+config+"'<<': literal\n...\n# end\n"), "local", "update", "first", "192.0.2.3", "")
	if err != nil || !strings.Contains(string(out), "192.0.2.3") {
		t.Fatalf("single document with explicit markers: %v", err)
	}
}
