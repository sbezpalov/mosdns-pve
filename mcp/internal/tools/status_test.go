package tools

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestStatusFileCounts(t *testing.T) {
	s := &Service{Dir: t.TempDir()}
	dir := filepath.Join(s.Dir, "lists")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "ru-domains.txt")
	for _, tc := range []struct {
		body  string
		lines int
		rules int
	}{
		{"", 0, 0},
		{"# comment\r\n\r\ndomain:a.example\r\ndomain:b.example", 4, 2},
		{"domain:a.example # note\n", 1, 1},
	} {
		if err := os.WriteFile(path, []byte(tc.body), 0o600); err != nil {
			t.Fatal(err)
		}
		view, err := s.Status(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		if len(view.Files) != 1 {
			t.Fatalf("файлы: %+v", view.Files)
		}
		got := view.Files[0]
		if got.Lines != tc.lines || got.Rules != tc.rules || got.Bytes != int64(len(tc.body)) {
			t.Errorf("неверные счётчики: %+v", got)
		}
	}

	body := "domain:a.example\n" + strings.Repeat("x", 1<<20)
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	if view, err := s.Status(t.Context()); err == nil || !strings.Contains(err.Error(), "ru-domains.txt") {
		t.Fatalf("ошибка чтения скрыта: %+v, %v", view.Files, err)
	}
}
