//go:build unix

package runtime

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func TestApplyKeepsConfigDirectoriesTraversableUnderRestrictedUmask(t *testing.T) {
	previousUmask := syscall.Umask(0o077)
	t.Cleanup(func() { syscall.Umask(previousUmask) })
	dir := t.TempDir()
	existing := filepath.Join(dir, "conf.d")
	if err := os.Mkdir(existing, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(existing, 0o750); err != nil {
		t.Fatal(err)
	}
	checkErr := errors.New("отказ проверки")
	check := checkFunc(func(context.Context, string) error { return checkErr })
	_, err := Apply(context.Background(), dir, check, []Change{
		{Rel: "generated/ptr-home.txt", Data: []byte("ptr fixture\n")},
		{Rel: "conf.d/fixture.yaml", Data: []byte("plugins: []\n")},
	})
	if !errors.Is(err, checkErr) {
		t.Fatalf("Apply: %v", err)
	}
	for _, item := range []struct {
		name string
		mode os.FileMode
	}{
		{"generated", 0o755},
		{"conf.d", 0o750},
	} {
		info, err := os.Stat(filepath.Join(dir, item.name))
		if err != nil {
			t.Fatal(err)
		}
		if mode := info.Mode().Perm(); mode != item.mode {
			t.Errorf("%s: права %04o, ожидались %04o", item.name, mode, item.mode)
		}
	}
}

func TestSaveLastGoodRejectsSymlinkConfig(t *testing.T) {
	dir := t.TempDir()
	outside := filepath.Join(dir, "outside.txt")
	if err := os.WriteFile(outside, []byte("secret\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(dir, "hosts-home.txt")); err != nil {
		t.Fatal(err)
	}
	if err := SaveLastGood(dir); err == nil {
		t.Fatal("SaveLastGood принял символическую ссылку")
	}
}
