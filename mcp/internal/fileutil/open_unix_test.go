//go:build linux || darwin

package fileutil

import (
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestRejectFIFOWithoutWriter(t *testing.T) {
	path := filepath.Join(t.TempDir(), "pipe")
	if err := syscall.Mkfifo(path, 0o600); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		f, _, err := OpenRegular(path)
		if f != nil {
			f.Close()
		}
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("FIFO принят как обычный файл")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("открытие FIFO заблокировано")
	}
}
