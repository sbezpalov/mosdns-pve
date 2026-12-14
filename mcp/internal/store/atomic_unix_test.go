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

func TestAtomicWriteBackupAndRestorePreserveOwnership(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "hosts-home.txt")
	const original = "dns.home.arpa 10.10.10.53\n"
	const mode = 0o640
	if err := WriteAtomic(path, []byte(original), mode); err != nil {
		t.Fatal(err)
	}
	ownership := func(path string) (int, int) {
		t.Helper()
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		attrs := info.Sys().(*syscall.Stat_t)
		return int(attrs.Uid), int(attrs.Gid)
	}
	defaultUID, defaultGID := ownership(path)
	uid, gid := defaultUID, defaultGID
	if os.Geteuid() == 0 {
		uid, gid = 65534, 65534
	} else {
		groups, err := os.Getgroups()
		if err != nil {
			t.Fatal(err)
		}
		for _, group := range groups {
			if group != defaultGID {
				gid = group
				break
			}
		}
	}
	if uid == defaultUID && gid == defaultGID {
		t.Skip("для проверки нужна отличающаяся группа файла")
	}
	if err := os.Chown(path, uid, gid); err != nil {
		t.Skipf("тестовая файловая система отклонила смену владельца: %v", err)
	}
	assertOwner := func(stage, name string) {
		t.Helper()
		if gotUID, gotGID := ownership(name); gotUID != uid || gotGID != gid {
			t.Errorf("%s: владелец %d:%d, ожидался %d:%d", stage, gotUID, gotGID, uid, gid)
		}
	}
	backup, err := Backup(dir, path)
	if err != nil {
		t.Fatal(err)
	}
	assertOwner("резервная копия", backup)
	if err := WriteAtomic(path, []byte("dns.home.arpa 10.10.10.99\n"), mode); err != nil {
		t.Fatal(err)
	}
	assertOwner("атомарная запись", path)
	if err := os.Chown(path, defaultUID, defaultGID); err != nil {
		t.Fatal(err)
	}
	if err := Restore(path, backup); err != nil {
		t.Fatal(err)
	}
	assertOwner("откат", path)
	data, err := os.ReadFile(path)
	if err != nil || string(data) != original {
		t.Fatalf("после отката содержимое %q, ошибка %v", data, err)
	}
}

func TestAtomicRejectsSymlinksAndFIFOs(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "real.txt")
	if err := os.WriteFile(target, []byte("ok\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link.txt")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	dangling := filepath.Join(dir, "dangling.txt")
	if err := os.Symlink(filepath.Join(dir, "missing.txt"), dangling); err != nil {
		t.Fatal(err)
	}
	fifo := filepath.Join(dir, "pipe")
	if err := syscall.Mkfifo(fifo, 0o600); err != nil {
		t.Fatal(err)
	}

	for _, path := range []string{link, dangling, fifo} {
		if _, err := Backup(dir, path); err == nil {
			t.Fatalf("Backup принял %s", path)
		}
		if err := WriteAtomic(path, []byte("x\n"), 0o644); err == nil {
			t.Fatalf("WriteAtomic принял %s", path)
		}
		if err := CopyAtomic(filepath.Join(dir, "copy.txt"), path); err == nil {
			t.Fatalf("CopyAtomic принял %s", path)
		}
		if err := CopyAtomic(path, target); err == nil {
			t.Fatalf("CopyAtomic перезаписал %s", path)
		}
		if err := Restore(filepath.Join(dir, "restored.txt"), path); err == nil {
			t.Fatalf("Restore принял копию %s", path)
		}
		if err := Restore(path, target); err == nil {
			t.Fatalf("Restore перезаписал %s", path)
		}
		if err := Restore(path, ""); err == nil {
			t.Fatalf("Restore принял %s для удаления", path)
		}
		if _, err := os.Lstat(path); err != nil {
			t.Fatalf("Restore повредил %s: %v", path, err)
		}
	}
	if _, err := os.Lstat(dangling); err != nil {
		t.Fatalf("битая ссылка повреждена: %v", err)
	}
}
