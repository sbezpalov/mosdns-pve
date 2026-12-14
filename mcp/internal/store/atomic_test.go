package store

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRestoreAbsent(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "hosts-home.txt")
	if err := os.WriteFile(path, []byte("new"), 0o644); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := Restore(path, ""); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Fatalf("expected missing file, got %v", err)
		}
	}
	if err := os.Mkdir(path, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := Restore(path, ""); err == nil {
		t.Error("rollback accepted a directory")
	}
	if info, err := os.Lstat(path); err != nil || !info.IsDir() {
		t.Fatalf("rollback damaged the directory: %v", err)
	}
}
