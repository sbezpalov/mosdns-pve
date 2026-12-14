package runtime

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
)

// Проверяем путь до открытия устройства и тип фактически открытого файла.
func openLockFile(path string) (*os.File, error) {
	info, err := os.Lstat(path)
	if err == nil && !info.Mode().IsRegular() {
		return nil, fmt.Errorf("блокировка %s: требуется обычный файл без ссылки", path)
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("блокировка %s: %w", path, err)
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|lockOpenFlags, 0o600)
	if err != nil {
		return nil, fmt.Errorf("блокировка %s: %w", path, err)
	}
	info, err = file.Stat()
	if err == nil && !info.Mode().IsRegular() {
		err = errors.New("требуется обычный файл")
	}
	if err != nil {
		_ = file.Close()
		return nil, fmt.Errorf("блокировка %s: %w", path, err)
	}
	return file, nil
}

var dirLocks struct {
	mu sync.Mutex
	m  map[string]chan struct{}
}

// AcquireInProcessLock сериализует операции в текущем процессе по каталогу конфигурации.
func AcquireInProcessLock(ctx context.Context, dir string) (func(), error) {
	_, unlock, err := acquireInProcessLock(ctx, dir)
	return unlock, err
}

func acquireInProcessLock(ctx context.Context, dir string) (string, func(), error) {
	if err := ctx.Err(); err != nil {
		return "", nil, err
	}
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", nil, err
	}
	key := filepath.Clean(abs)
	dirLocks.mu.Lock()
	if dirLocks.m == nil {
		dirLocks.m = make(map[string]chan struct{})
	}
	sem, ok := dirLocks.m[key]
	if !ok {
		sem = make(chan struct{}, 1)
		dirLocks.m[key] = sem
	}
	dirLocks.mu.Unlock()
	select {
	case sem <- struct{}{}:
		return key, func() { <-sem }, nil
	case <-ctx.Done():
		return "", nil, ctx.Err()
	}
}
