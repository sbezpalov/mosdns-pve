package tools

import (
	"os"
	"path/filepath"
	"testing"
)

func explainFixture(t *testing.T, files map[string]string) *Service {
	t.Helper()
	dir := t.TempDir()
	for name, data := range files {
		path := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	return &Service{Dir: dir}
}

func TestExplainAAAAPolicySpacing(t *testing.T) {
	s := explainFixture(t, map[string]string{"conf.d/aaaa-policy.yaml": blockPolicy})
	got, err := s.Explain(t.Context(), "world.example", "AAAA", "")
	if err != nil || got.Verdict != "AAAA_BLOCKED" {
		t.Fatalf("AAAA policy: %+v, %v", got, err)
	}
}

func TestExplainLocalZoneRecords(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"local-zones.txt":           "home.arpa\n",
		"generated/local-names.txt": "full:alias.home.arpa\n",
		"local-records.txt": `; comment
text.home.arpa. TXT "a  b;#c" ; ignored
order.home.arpa. IN 300 TXT "quoted \"; part" ; comment
alias.home.arpa. 300 IN CNAME text.home.arpa. ; comment
`,
	})
	for _, c := range []struct{ name, kind, data string }{
		{"text.home.arpa", "TXT", `"a  b;#c"`},
		{"order.home.arpa", "TXT", `"quoted \"; part"`},
		{"alias.home.arpa", "CNAME", "text.home.arpa."},
		{"alias.home.arpa", "A", ""},
		{"alias.home.arpa", "ANY", ""},
	} {
		got, err := s.Explain(t.Context(), c.name, c.kind, "")
		if err != nil || got.RCode != "NOERROR" || got.Matched == nil {
			t.Fatalf("%s %s: got %+v, %v", c.name, c.kind, got, err)
		}
		if c.data == "" {
			if got.Verdict != "LOCAL_NODATA" {
				t.Errorf("expected NODATA for %s: %+v", c.kind, got)
			}
		} else if got.Verdict != "LOCAL_RECORD" || got.Matched.RData != c.data {
			t.Errorf("%s %s: got %+v", c.name, c.kind, got.Matched)
		}
	}
}

func TestExplainSplitHorizonMissingFamily(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"hosts-override.txt": "v4.example 192.0.2.1\nv6.example 2001:db8::1\n",
		"force-block.txt":    "v4.example\n",
		"ad-zones.txt":       "v6.example\n",
	})
	for _, c := range []struct{ name, kind, want string }{
		{"v4.example", "AAAA", "SPLIT_HORIZON"},
		{"v6.example", "A", "SPLIT_HORIZON"},
		{"v4.example", "HTTPS", "BLOCKED_FORCE"},
		{"v6.example", "TXT", "AD_FORWARD"},
	} {
		got, err := s.Explain(t.Context(), c.name, c.kind, "")
		if err != nil || got.Verdict != c.want {
			t.Errorf("%s %s: got %+v, %v", c.name, c.kind, got, err)
		}
		if c.want == "SPLIT_HORIZON" && (got.RCode != "NOERROR" || got.Matched == nil || len(got.Matched.Answers) != 0 || len(got.Notes) == 0) {
			t.Errorf("expected NODATA with explanation: %+v", got)
		}
	}
}
