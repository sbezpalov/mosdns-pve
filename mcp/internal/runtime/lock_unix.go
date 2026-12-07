//go:build unix

package runtime

import (
	"fmt"
	"os"
	"path/filepath"
	"syscall"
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
