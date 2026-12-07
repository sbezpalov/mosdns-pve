//go:build unix

package runtime

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

func lockDir(dir string) (func(), error) {
	root, releaseMem, err := acquireInProcessLock(dir)
	if err != nil {
		return nil, err
	}
	backup := filepath.Join(root, ".mcp-backup")
	if err := os.MkdirAll(backup, 0o700); err != nil {
		releaseMem()
		return nil, err
	}
	releaseFile, err := lockFile(filepath.Join(backup, "lock"), syscall.LOCK_EX)
	if err != nil {
		releaseMem()
		return nil, err
	}
	return func() {
		releaseFile()
		releaseMem()
	}, nil
}

func tryMaintenanceLock(path string) (func(), error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	file, err := tryPublicationLock(path)
	if err != nil {
		return nil, err
	}
	return func() { _ = file.Close() }, nil
}

func lockFile(path string, operation int) (func(), error) {
	file, err := flockFile(path, operation)
	if err != nil {
		return nil, err
	}
	return func() { _ = file.Close() }, nil
}

func tryPublicationLock(path string) (*os.File, error) {
	return flockFile(path, syscall.LOCK_EX|syscall.LOCK_NB)
}

func waitForStartup(ctx context.Context, path string) (*os.File, error) {
	ctx, cancel := context.WithTimeout(ctx, 35*time.Second)
	defer cancel()
	ticker := time.NewTicker(50 * time.Millisecond)
	defer ticker.Stop()
	for {
		file, err := tryPublicationLock(path)
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			return file, err
		}
		select {
		case <-ctx.Done():
			return nil, fmt.Errorf("mosdns ещё загружает конфигурацию (%s): %w", path, ctx.Err())
		case <-ticker.C:
		}
	}
}

func flockFile(path string, operation int) (*os.File, error) {
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("блокировка %s: %w", path, err)
	}
	if err := syscall.Flock(int(file.Fd()), operation); err != nil {
		_ = file.Close()
		return nil, fmt.Errorf("блокировка %s: %w", path, err)
	}
	return file, nil
}
