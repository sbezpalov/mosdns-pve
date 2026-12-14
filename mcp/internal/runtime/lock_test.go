package runtime

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func rejectLockPath(t *testing.T, path string) {
	t.Helper()
	f, err := openLockFile(path)
	if f != nil {
		f.Close()
	}
	if f != nil || err == nil {
		t.Fatalf("принят недопустимый файл блокировки %q", path)
	}
}

func TestLockFileType(t *testing.T) {
	dir := t.TempDir()
	rejectLockPath(t, dir)
	rejectLockPath(t, os.DevNull)
	path := filepath.Join(dir, "lock")
	for range 2 {
		f, err := openLockFile(path)
		if err != nil {
			t.Fatal(err)
		}
		f.Close()
	}
}

func TestLockFileSymlink(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target")
	link := filepath.Join(dir, "lock")
	if err := os.Symlink(target, link); err != nil {
		if runtime.GOOS == "windows" {
			t.Skipf("символические ссылки недоступны: %v", err)
		}
		t.Fatal(err)
	}
	rejectLockPath(t, link)
	if _, err := os.Stat(target); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("создан файл по оборванной ссылке")
	}
	if err := os.WriteFile(target, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	rejectLockPath(t, link)
}
