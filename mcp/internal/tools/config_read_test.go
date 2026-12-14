package tools

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/runtime"
)

func TestConfigReadRejectsDevice(t *testing.T) {
	s := &Service{Dir: filepath.Dir(os.DevNull)}
	if _, err := s.read(filepath.Base(os.DevNull)); err == nil {
		t.Fatal("устройство принято за пустой файл конфигурации")
	}
}

func TestRollbackChecksCurrentFileType(t *testing.T) {
	for _, saved := range []bool{true, false} {
		s := &Service{Dir: t.TempDir()}
		path := filepath.Join(s.Dir, "config.yaml")
		if saved {
			if err := os.WriteFile(path, []byte("plugins: []\n"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		if err := runtime.SaveLastGood(s.Dir); err != nil {
			t.Fatal(err)
		}
		if saved {
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
			if _, err := s.Rollback(t.Context(), false, true, false, false); err != nil {
				t.Fatalf("нельзя восстановить отсутствующий файл: %v", err)
			}
		}
		if err := os.Mkdir(path, 0o700); err != nil {
			t.Fatal(err)
		}
		if _, err := s.Rollback(t.Context(), false, true, false, false); err == nil || !strings.Contains(err.Error(), "config.yaml") {
			t.Errorf("снимок с файлом=%t, план отката принял каталог: %v", saved, err)
		}
	}
}
