package config

import (
	"path/filepath"
	"runtime"
	"testing"
)

func TestValidateTransport(t *testing.T) {
	base := Config{Transport: "stdio", Dir: "/etc/mosdns", Listen: "127.0.0.1:8765", SocketMode: 0o660}
	if err := base.Validate(false); err != nil {
		t.Fatal(err)
	}
	httpLocal := base
	httpLocal.Transport = "http"
	if err := httpLocal.Validate(false); err == nil {
		t.Fatal("loopback TCP-слушатель без токена не должен приниматься")
	}
	if err := httpLocal.Validate(true); err != nil {
		t.Fatal(err)
	}
	remote := httpLocal
	remote.Listen = "10.10.10.53:8765"
	if err := remote.Validate(true); err == nil {
		t.Fatal("удалённый слушатель без TLS принят")
	}
	remote.TLSCert = "/etc/mosdns-mcp/tls/cert.pem"
	remote.TLSKey = "/etc/mosdns-mcp/tls/key.pem"
	if err := remote.Validate(false); err == nil {
		t.Fatal("удалённый слушатель без токена принят")
	}
	if err := remote.Validate(true); err != nil {
		t.Fatal(err)
	}
	sock := httpLocal
	sock.Listen = "/run/mosdns-mcp.sock"
	sock.SocketMode = 0o666
	if err := sock.Validate(false); err == nil {
		t.Fatal("сокет с записью для остальных принят")
	}
	sock.SocketMode = 0o660
	if err := sock.Validate(false); err != nil {
		t.Fatal(err)
	}
	onlyCert := httpLocal
	onlyCert.TLSCert = "/tmp/cert.pem"
	if err := onlyCert.Validate(false); err == nil {
		t.Fatal("сертификат без ключа принят")
	}
}

func TestFromEnvDefaults(t *testing.T) {
	cfg, err := FromEnv(func(string) string { return "" })
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Transport != "stdio" || cfg.APIURL != "http://127.0.0.1:9099" || cfg.Dir != "/etc/mosdns" {
		t.Fatalf("%+v", cfg)
	}
	if cfg.SocketMode != 0o660 {
		t.Fatalf("режим %o", cfg.SocketMode)
	}
	if runtime.GOOS == "linux" && cfg.MaintenanceLock != "/run/mosdns-maintenance.flock" {
		t.Fatalf("путь блокировки %q", cfg.MaintenanceLock)
	}
}

func TestMaintenanceLockOverride(t *testing.T) {
	path := filepath.Join(t.TempDir(), "maintenance.flock")
	cfg, err := FromEnv(func(key string) string {
		if key == "MAINTENANCE_LOCK" {
			return path
		}
		return ""
	})
	if err != nil || cfg.MaintenanceLock != path {
		t.Fatalf("путь блокировки %q: %v", cfg.MaintenanceLock, err)
	}
}
