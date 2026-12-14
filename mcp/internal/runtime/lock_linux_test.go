package runtime

import (
	"path/filepath"
	"syscall"
	"testing"
)

func TestRejectFIFOLock(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lock")
	if err := syscall.Mkfifo(path, 0o600); err != nil {
		t.Fatal(err)
	}
	rejectLockPath(t, path)
	if f, err := tryPublicationLock(path); err == nil {
		f.Close()
		t.Fatal("блокировка публикации приняла FIFO")
	}
	if release, err := lockFileCtx(t.Context(), path); err == nil {
		release()
		t.Fatal("блокировка каталога приняла FIFO")
	}
}
