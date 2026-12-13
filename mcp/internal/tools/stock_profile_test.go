package tools

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestStockProfileTransfer(t *testing.T) {
	dir := filepath.Join("..", "..", "..", "mosdns")
	if _, err := os.Stat(dir); os.IsNotExist(err) {
		t.Skip("standalone MCP module without the mosdns kit")
	}
	files := map[string]string{}
	for _, file := range []string{
		"hosts-home.txt", "local-zones.txt", "ptr-nets.txt", "ad-zones.txt",
		"allow-domains.txt", "force-block.txt", "extra-allow.txt", "extra-block.txt", "extra-ru.txt",
		"conf.d/forward-local.yaml", "conf.d/forward-foreign.yaml", "conf.d/forward-router.yaml",
		"conf.d/forward-ad.yaml", "conf.d/aaaa-policy.yaml", "conf.d/aaaa-policy.pass.yaml", "conf.d/aaaa-policy.block.yaml",
	} {
		files[file] = readFile(t, dir, file)
	}
	source := explainFixture(t, files)
	profile, err := source.ExportProfile(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	files[generatedHostsNode] = "dns.home.arpa 10.10.10.54\n#lan: dns.lan 10.10.10.54\n"
	files["hosts-home.txt"] = ""
	target := explainFixture(t, files)
	target.Check = checkFunc(func(context.Context, string) error { return nil })
	result, err := target.ImportProfile(t.Context(), profile, false, true, false)
	if err != nil || !result.Applied {
		t.Fatalf("profile import: applied=%v, err=%v", result.Applied, err)
	}
	ptr := readFile(t, target.Dir, generatedPTR)
	if !strings.Contains(ptr, "54.10.10.10.in-addr.arpa. 300 IN PTR dns.home.arpa.") ||
		strings.Contains(ptr, "53.10.10.10.in-addr.arpa. 300 IN PTR dns.home.arpa.") {
		t.Fatal("PTR does not match the receiving node")
	}
	after, err := target.ExportProfile(t.Context())
	if err != nil || after.Fingerprint != profile.Fingerprint {
		t.Fatalf("profile mismatch: %s vs %s, err=%v", profile.Fingerprint, after.Fingerprint, err)
	}
}
