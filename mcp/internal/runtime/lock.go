package runtime

import (
	"context"
	"path/filepath"
	"sync"
)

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
