package tools

import (
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestShowListenRejectsPipeWithoutWriter(t *testing.T) {
	s := &Service{Dir: t.TempDir()}
	if err := syscall.Mkfifo(filepath.Join(s.Dir, "config.yaml"), 0o600); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := s.ShowListen(t.Context())
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("конфигурация прочитана из FIFO")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("чтение конфигурации зависло на FIFO")
	}
}
