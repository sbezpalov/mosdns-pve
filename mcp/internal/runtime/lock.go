package runtime

import (
	"path/filepath"
	"sync"
)

var dirLocks struct {
	mu sync.Mutex
	m  map[string]*sync.Mutex
}

func acquireInProcessLock(dir string) (string, func(), error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", nil, err
	}
	key := filepath.Clean(abs)
	dirLocks.mu.Lock()
	if dirLocks.m == nil {
		dirLocks.m = make(map[string]*sync.Mutex)
	}
	lk, ok := dirLocks.m[key]
	if !ok {
		lk = &sync.Mutex{}
		dirLocks.m[key] = lk
	}
	dirLocks.mu.Unlock()
	lk.Lock()
	return key, lk.Unlock, nil
}
