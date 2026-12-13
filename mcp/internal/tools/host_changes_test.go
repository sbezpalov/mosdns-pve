package tools

import (
	"strings"
	"testing"
)

func TestPTRPreviewUsesNodeBeforeSharedHosts(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"hosts-home.txt":   "alias.home.arpa 10.10.10.53\n",
		"local-zones.txt":  "home.arpa\n",
		"ptr-nets.txt":     "10.10.10.0/24\n",
		generatedHostsNode: "dns.home.arpa 10.10.10.53\n#lan: dns.lan 10.10.10.53\n",
	})
	view, err := s.ShowHosts(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	change, err := s.SetHost(t.Context(), "update", "alias.home.arpa", "10.10.10.53", true, false, false)
	if err != nil {
		t.Fatal(err)
	}
	if view.PTRPreview != change.Preview[generatedPTR] || view.PTRPreview != "53.10.10.10.in-addr.arpa. 300 IN PTR dns.home.arpa.\n" {
		t.Fatalf("show=%q update=%q", view.PTRPreview, change.Preview[generatedPTR])
	}
}

func TestHostChangesRejectUnreadableSources(t *testing.T) {
	for _, path := range []string{generatedHostsNode, "local-records.txt"} {
		t.Run(path, func(t *testing.T) {
			s := explainFixture(t, map[string]string{
				"hosts-home.txt":  "wb.home.arpa 10.10.10.2\n",
				"local-zones.txt": "home.arpa\n",
				path + "/child":   "",
			})
			result, err := s.SetHost(t.Context(), "add", "cam.home.arpa", "10.10.10.18", true, false, false)
			if err == nil || !strings.Contains(err.Error(), path) || len(result.Preview) != 0 {
				t.Fatalf("invalid source %s: preview=%v err=%v", path, result.Preview, err)
			}
		})
	}
}
