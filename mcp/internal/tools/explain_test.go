package tools

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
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

func TestExplainAdsPolicy(t *testing.T) {
	files := map[string]string{
		"lists/ads-domains.txt": "domain:ads.example\n",
		"extra-block.txt":       "full:manual.ads.example\n",
		"ads-exceptions.txt":    "full:ads.example\nfull:manual.ads.example\n",
		"lists/threat-ips.txt":  "198.51.100.77/32\n",
	}
	s := explainFixture(t, files)
	got, err := s.Explain(t.Context(), "ads.example", "A", "198.51.100.77")
	if err != nil || got.Verdict != "BLOCKED_THREAT_IP" || !strings.Contains(strings.Join(got.Notes, " "), "ads-exceptions.txt:1") {
		t.Fatalf("exception: %+v, %v", got, err)
	}
	for name, route := range map[string]string{"child.ads.example": "ads_domains", "manual.ads.example": "block_domains"} {
		got, err = s.Explain(t.Context(), name, "A", "")
		if err != nil || got.Route != route {
			t.Fatalf("%s: %+v, %v", name, got, err)
		}
	}
	files["lists/ads-domains.txt"] = "# ADS_FILTER=off\n"
	got, err = explainFixture(t, files).Explain(t.Context(), "child.ads.example", "A", "")
	if err != nil || !strings.Contains(strings.Join(got.Notes, " "), "ADS_FILTER=off") {
		t.Fatalf("off: %+v, %v", got, err)
	}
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

func TestExplainCanceledScan(t *testing.T) {
	s := explainFixture(t, map[string]string{"extra-block.txt": "manual.example\n"})
	if err := os.Mkdir(filepath.Join(s.Dir, "ads-exceptions.txt"), 0o700); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if got, err := s.Explain(ctx, "manual.example", "A", ""); !errors.Is(err, context.Canceled) || got.Verdict != "" {
		t.Fatalf("отменённый запрос: %+v, %v", got, err)
	}
	if got, err := s.Explain(t.Context(), "manual.example", "A", ""); err != nil || got.Route != "block_domains" {
		t.Fatalf("ручной запрет не зависит от исключений: %+v, %v", got, err)
	}
}

func TestExplainUnreadableThreatList(t *testing.T) {
	s := explainFixture(t, map[string]string{"force-block.txt": "forced.example\n"})
	if got, err := s.Explain(t.Context(), "unknown.example", "A", ""); err != nil || got.Verdict != "ROUTE_FOREIGN" {
		t.Fatalf("отсутствующий фид: %+v, %v", got, err)
	}
	path := filepath.Join(s.Dir, "lists", "threat-domains.txt")
	if err := os.MkdirAll(path, 0o700); err != nil {
		t.Fatal(err)
	}
	check := func() {
		t.Helper()
		if got, err := s.Explain(t.Context(), "unknown.example", "A", ""); err == nil || !strings.Contains(err.Error(), "threat-domains.txt") || got.Verdict != "" {
			t.Errorf("повреждённый фид: %+v, %v", got, err)
		}
		if got, err := s.Explain(t.Context(), "forced.example", "A", ""); err != nil || got.Verdict != "BLOCKED_FORCE" {
			t.Errorf("приоритет ручного правила: %+v, %v", got, err)
		}
	}
	check()
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"\xff", strings.Repeat("x", 1<<20)} {
		if err := os.WriteFile(path, []byte(bad+"\ndomain:unknown.example\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		check()
	}
}

func TestExplainHostsPriority(t *testing.T) {
	data, err := os.ReadFile("../../../tests/fixtures/hosts-priority.txt")
	if err != nil {
		t.Fatal(err)
	}
	s := explainFixture(t, map[string]string{
		"hosts-override.txt":       string(data),
		"local-zones.txt":          "home.arpa\n",
		"hosts-home.txt":           "wb.home.arpa 192.0.2.12\n",
		"generated/hosts-node.txt": "wb.home.arpa 192.0.2.11\n",
	})
	for _, tc := range []struct {
		name, kind string
		line       int
		answer     string
	}{
		{"host.sub.demo.test", "A", 7, ""},
		{"host.sub.demo.test", "AAAA", 7, "2001:db8::7"},
		{"child.host.sub.demo.test", "A", 8, "192.0.2.8"},
		{"rx.sub.demo.test", "A", 5, "192.0.2.5"},
		{"rx.demo.example", "A", 2, "192.0.2.2"},
		{"ambiguous.demo.test", "A", 3, "192.0.2.3"},
		{"wb.home.arpa", "A", 1, "192.0.2.11"},
	} {
		got, err := s.Explain(t.Context(), tc.name, tc.kind, "")
		if err != nil || got.Matched == nil || got.Matched.Line != tc.line || strings.Join(got.Matched.Answers, ",") != tc.answer {
			t.Errorf("%s %s: %+v, %v", tc.name, tc.kind, got.Matched, err)
		}
	}
	for _, name := range []string{"ambiguous.demo.example", "rxambiguous.example"} {
		if _, err := s.Explain(t.Context(), name, "A", ""); err == nil || !strings.Contains(err.Error(), "неоднознач") {
			t.Errorf("%s: %v", name, err)
		}
		if got, err := s.Explain(t.Context(), name, "HTTPS", ""); err != nil || got.Verdict != "ROUTE_FOREIGN" {
			t.Errorf("%s: %+v, %v", name, got, err)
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
