package tools

import (
	"strings"
	"testing"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

func testProfile() HAProfile {
	return HAProfile{
		SchemaVersion: 1,
		LocalZones:    []store.Zone{{Name: "home.arpa", Active: true}},
		PTRNets:       []string{"10.10.10.0/24"},
	}
}

func TestProfilePartialForeignUpstreams(t *testing.T) {
	const file = "conf.d/forward-foreign.yaml"
	p := testProfile()
	p.Upstreams = []store.Upstream{{Group: "doh", Tag: "new_doh", Addr: "https://dns.example/dns-query"}}
	for _, invalid := range []bool{true, false} {
		current := "plugins: [{tag: forward_dot, args: {upstreams: [{tag: keep_dot, addr: 'tls://dns.example'}]}}]"
		if invalid {
			current = "plugins: ["
		}
		s := explainFixture(t, map[string]string{
			"hosts-home.txt":               "",
			"conf.d/aaaa-policy.pass.yaml": "plugins: []",
			file:                           current,
		})
		result, err := s.ImportProfile(t.Context(), p, true, false, false)
		if invalid {
			if err == nil || !strings.Contains(err.Error(), file) {
				t.Fatalf("invalid foreign config: err = %v, preview = %q", err, result.Preview[file])
			}
		} else if err != nil || !strings.Contains(result.Preview[file], "keep_dot") || !strings.Contains(result.Preview[file], "new_doh") {
			t.Fatalf("merged foreign config = %q, err = %v", result.Preview[file], err)
		}
	}
}

func TestProfileConflictingZoneStates(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"hosts-home.txt":               "",
		"conf.d/aaaa-policy.pass.yaml": "plugins: []",
	})
	p := testProfile()
	p.LocalZones = []store.Zone{{Name: "lan", Active: false}, {Name: "LAN", Active: true}}
	result, err := s.ImportProfile(t.Context(), p, true, false, false)
	if err == nil || !strings.Contains(err.Error(), "lan") {
		t.Fatalf("zones = %q, err = %v", result.Preview["local-zones.txt"], err)
	}
	p.LocalZones[0].Active = true
	result, err = s.ImportProfile(t.Context(), p, true, false, false)
	if err != nil || strings.Count(result.Preview["local-zones.txt"], " #lan") != 1 {
		t.Fatalf("equivalent zones = %q, err = %v", result.Preview["local-zones.txt"], err)
	}
}
