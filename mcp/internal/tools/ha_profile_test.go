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
