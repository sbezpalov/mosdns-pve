package tools

import (
	"strings"
	"testing"
)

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
