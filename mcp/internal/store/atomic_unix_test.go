//go:build unix

package store

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func TestRestorePreservesModeUnderRestrictedUmask(t *testing.T) {
	previousUmask := syscall.Umask(0o077)
	t.Cleanup(func() { syscall.Umask(previousUmask) })
	dir := t.TempDir()
	path := filepath.Join(dir, "hosts-home.txt")
	const original = "dns.home.arpa 10.10.10.53\n"
	const originalMode = 0o644
	if err := WriteAtomic(path, []byte(original), originalMode); err != nil {
		t.Fatal(err)
	}
	backup, err := Backup(dir, path)
	if err != nil {
		t.Fatal(err)
	}
	if err := WriteAtomic(path, []byte("dns.home.arpa 10.10.10.99\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := Restore(path, backup); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if mode := info.Mode().Perm(); mode != originalMode {
		t.Fatalf("после отката права %04o, ожидались %04o", mode, originalMode)
	}
	data, err := os.ReadFile(path)
	if err != nil || string(data) != original {
		t.Fatalf("после отката содержимое %q, ошибка %v", data, err)
	}
}
