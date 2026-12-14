package fileutil

import (
	"os"
	"testing"
)

func TestRejectSpecialFiles(t *testing.T) {
	for _, path := range []string{os.DevNull, t.TempDir()} {
		f, info, err := OpenRegular(path)
		if f != nil {
			f.Close()
		}
		if err == nil || f != nil || info != nil {
			t.Errorf("принят специальный файл %q", path)
		}
	}
}
