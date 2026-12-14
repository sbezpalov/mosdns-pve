//go:build windows

package runtime

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
)

const lockOpenFlags = 0

func lockDir(ctx context.Context, dir string) (func(), error) {
	root, releaseMem, err := acquireInProcessLock(ctx, dir)
	if err != nil {
		return nil, err
	}
	backup := filepath.Join(root, ".mcp-backup")
	if err := os.MkdirAll(backup, 0o700); err != nil {
		releaseMem()
		return nil, err
	}
	file, err := openLockFile(filepath.Join(backup, "lock"))
	if err != nil {
		releaseMem()
		return nil, err
	}
	_ = file.Close()
	return releaseMem, nil
}

func tryMaintenanceLock(path string) (func(), error) {
	return nil, fmt.Errorf("файловая блокировка обслуживания %s требует Unix", path)
}

func tryPublicationLock(path string) (*os.File, error) {
	return nil, fmt.Errorf("файловая блокировка публикации %s требует Unix", path)
}

func waitForStartup(_ context.Context, path string) (*os.File, error) {
	return tryPublicationLock(path)
}
