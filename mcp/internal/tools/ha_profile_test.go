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

func TestProfileRequiresRequestedAAAATemplate(t *testing.T) {
	p := testProfile()
	p.AAAABlocked = true
	const template = "conf.d/aaaa-policy.block.yaml"
	for _, file := range []string{"unrelated", template + "/child", template} {
		s := explainFixture(t, map[string]string{
			"hosts-home.txt":          "",
			"conf.d/aaaa-policy.yaml": "pass",
			file:                      "",
		})
		result, err := s.ImportProfile(t.Context(), p, true, false, false)
		if err == nil || !strings.Contains(err.Error(), template) || len(result.Preview) != 0 {
			t.Errorf("fixture %s: preview=%v err=%v", file, result.Preview, err)
		}
		if _, err := s.SetPolicy(t.Context(), "block", "", true, false, false); err == nil {
			t.Errorf("set_policy accepted invalid template %s", file)
		}
	}
}

func TestProfileUsesValidatedUpstreams(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"hosts-home.txt":               "",
		"conf.d/aaaa-policy.pass.yaml": "plugins: []",
	})
	p := testProfile()
	p.Upstreams = []store.Upstream{{Group: "local", Tag: " local_1 ", Addr: " 192.0.2.1 ", DialAddr: "  "}}
	result, err := s.ImportProfile(t.Context(), p, true, false, false)
	if err != nil {
		t.Fatal(err)
	}
	doc := result.Preview["conf.d/forward-local.yaml"]
	if strings.Contains(doc, "dial_addr:") || !strings.Contains(doc, "tag: local_1\n") || !strings.Contains(doc, "addr: 192.0.2.1\n") {
		t.Errorf("noncanonical upstream: %q", doc)
	}
	p.Upstreams = append(p.Upstreams, store.Upstream{Group: "local", Tag: "LOCAL_1", Addr: "192.0.2.2"})
	if _, err := s.ImportProfile(t.Context(), p, true, false, false); err == nil {
		t.Fatal("duplicate tag accepted after trimming")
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
