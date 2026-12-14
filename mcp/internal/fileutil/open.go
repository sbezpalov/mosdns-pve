// Package fileutil проверяет файлы при открытии для чтения.
package fileutil

import (
	"fmt"
	"os"
)

// OpenRegular проверяет открытый дескриптор. На Unix открытие FIFO
// без писателя не должно блокировать запуск службы до вызова Stat.
func OpenRegular(path string) (*os.File, os.FileInfo, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|nonblock, 0)
	if err != nil {
		return nil, nil, err
	}
	info, err := f.Stat()
	if err == nil && !info.Mode().IsRegular() {
		err = fmt.Errorf("%s должен быть обычным файлом", path)
	}
	if err != nil {
		f.Close()
		return nil, nil, err
	}
	return f, info, nil
}
