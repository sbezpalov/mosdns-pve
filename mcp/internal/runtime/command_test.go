package runtime

import (
	"strings"
	"testing"
)

func TestSanitizedEnvStripsMCPSecrets(t *testing.T) {
	t.Setenv("MOSDNS_MCP_TOKEN", "secret-token-value")
	t.Setenv("MOSDNS_MCP_ACL", "10.0.0.0/8")
	t.Setenv("MOSDNS_DIR", "/old/dir")
	env := sanitizedEnv("/etc/mosdns")
	foundDir := 0
	for _, item := range env {
		if strings.HasPrefix(item, "MOSDNS_MCP_") {
			t.Fatalf("переменная MCP утекла в дочерний процесс: %s", item)
		}
		if item == "MOSDNS_DIR=/etc/mosdns" {
			foundDir++
		} else if strings.HasPrefix(item, "MOSDNS_DIR=") {
			t.Fatalf("старый MOSDNS_DIR остался: %s", item)
		}
	}
	if foundDir != 1 {
		t.Fatalf("ожидался ровно один MOSDNS_DIR=/etc/mosdns, получено %d", foundDir)
	}
}
