//go:build unix

package fileutil

import "syscall"

const nonblock = syscall.O_NONBLOCK
