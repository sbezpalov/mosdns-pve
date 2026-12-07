//go:build unix

package main

import (
	"net"
	"os"
	"path/filepath"
	"sync"
	"syscall"
)

var unixUmaskMu sync.Mutex

type unlinkUnixListener struct {
	net.Listener
	path string
	once sync.Once
}

func (l *unlinkUnixListener) Close() error {
	err := l.Listener.Close()
	l.once.Do(func() {
		_ = os.Remove(l.path)
	})
	return err
}

// listenUnix исключает окно с правами по умолчанию между bind и chmod:
// сокет создаётся в приватном каталоге 0700 и после Chmod переносится на место,
// а при слишком длинном пути для sun_path создаётся под процессным umask 0077.
func listenUnix(path string, mode os.FileMode) (net.Listener, error) {
	if err := removeStaleSocket(path); err != nil {
		return nil, err
	}
	dir := filepath.Dir(path)
	if stageDir, err := os.MkdirTemp(dir, ".s"); err == nil {
		tmpSock := filepath.Join(stageDir, "s")
		if len(tmpSock) < 104 {
			ln, err := net.Listen("unix", tmpSock)
			if err != nil {
				_ = os.RemoveAll(stageDir)
				return nil, err
			}
			if uln, ok := ln.(*net.UnixListener); ok {
				uln.SetUnlinkOnClose(false)
			}
			if err := os.Chmod(tmpSock, mode); err != nil {
				_ = ln.Close()
				_ = os.RemoveAll(stageDir)
				return nil, err
			}
			if err := os.Rename(tmpSock, path); err != nil {
				_ = ln.Close()
				_ = os.RemoveAll(stageDir)
				return nil, err
			}
			_ = os.Remove(stageDir)
			return &unlinkUnixListener{Listener: ln, path: path}, nil
		}
		_ = os.RemoveAll(stageDir)
	}

	unixUmaskMu.Lock()
	old := syscall.Umask(0o077)
	ln, err := net.Listen("unix", path)
	syscall.Umask(old)
	unixUmaskMu.Unlock()
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, mode); err != nil {
		_ = ln.Close()
		return nil, err
	}
	return ln, nil
}
