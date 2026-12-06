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
	file, err := os.OpenFile(filepath.Join(backup, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		releaseMem()
		return nil, err
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX); err != nil {
		_ = file.Close()
		releaseMem()
		return nil, fmt.Errorf("блокировка %s: %w", dir, err)
	}
	return func() {
		_ = syscall.Flock(int(file.Fd()), syscall.LOCK_UN)
		_ = file.Close()
		releaseMem()
	}, nil
}
