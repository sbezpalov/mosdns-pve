//go:build unix

package store

import (
	"fmt"
	"os"
	"syscall"
)

func preserveOwnership(file *os.File, source os.FileInfo) error {
	info, err := file.Stat()
	if err != nil {
		return err
	}
	src, sourceOK := source.Sys().(*syscall.Stat_t)
	dst, destOK := info.Sys().(*syscall.Stat_t)
	if !sourceOK || !destOK {
		return fmt.Errorf("не удалось прочитать UID и GID файла")
	}
	uid, gid := -1, -1
	if src.Uid != dst.Uid {
		uid = int(src.Uid)
	}
	if src.Gid != dst.Gid {
		gid = int(src.Gid)
	}
	if uid == -1 && gid == -1 {
		return nil
	}
	return file.Chown(uid, gid)
}
