package store

import (
	"strings"
	"testing"
)

func TestMutationRequiresUnambiguousYAML(t *testing.T) {
	const config = "plugins:\n  - tag: forward_local\n    type: forward\n    args:\n      upstreams:\n        - tag: first\n          addr: 192.0.2.1\n"
	for name, data := range map[string]string{
		"second document":  config + "---\nother: retained\n",
		"broken document":  config + "---\nother: [\n",
		"duplicate root":   config + "plugins: []\n",
		"duplicate nested": config + "          'addr': 192.0.2.2\n",
		"complex key":      config + "? [one, two]\n: value\n",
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
	out, err := MutateUpstream([]byte("---\n"+config+"...\n# end\n"), "local", "update", "first", "192.0.2.3", "")
	if err != nil || !strings.Contains(string(out), "192.0.2.3") {
		t.Fatalf("single document with explicit markers: %v", err)
	}
}
