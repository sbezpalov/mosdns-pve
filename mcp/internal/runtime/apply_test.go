package runtime

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

type checkFunc func(context.Context, string) error

func (f checkFunc) Check(ctx context.Context, dir string) error { return f(ctx, dir) }

func TestApplyRollsBackWhenCheckFails(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "hosts-home.txt")
	if err := os.WriteFile(path, []byte("dns.home.arpa  10.10.10.53\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := Apply(context.Background(), dir, checkFunc(func(context.Context, string) error {
		return errors.New("пробный запуск не удался")
	}), []Change{{Rel: "hosts-home.txt", Data: []byte("dns.home.arpa  10.10.10.99\n")}})
	if err == nil {
		t.Fatal("ошибка проверки пропущена")
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "dns.home.arpa  10.10.10.53\n" {
		t.Fatalf("файл не откатился: %q", got)
	}
}

func TestApplyKeepsFileWhenCheckPasses(t *testing.T) {
	dir := t.TempDir()
	backups, err := Apply(context.Background(), dir, checkFunc(func(context.Context, string) error {
		return nil
	}), []Change{{Rel: "extra-block.txt", Data: []byte("ads.example\n")}})
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(filepath.Join(dir, "extra-block.txt"))
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "ads.example\n" {
		t.Fatalf("содержимое %q", got)
	}
	if _, ok := backups["extra-block.txt"]; !ok {
		t.Fatal("для нового файла нет записи о копии")
	}
}

func TestApplyRejectsRootAndDuplicates(t *testing.T) {
	dir := t.TempDir()
	okCheck := checkFunc(func(context.Context, string) error { return nil })
	if _, err := Apply(context.Background(), dir, okCheck, []Change{{Rel: ".", Data: []byte("x")}}); err == nil {
		t.Fatal("путь '.' принят")
	}
	if _, err := Apply(context.Background(), dir, okCheck, []Change{
		{Rel: "hosts-home.txt", Data: []byte("a")},
		{Rel: "extra-block.txt", Data: []byte("b")},
		{Rel: "hosts-home.txt", Data: []byte("c")},
	}); err == nil {
		t.Fatal("повторяющийся Rel принят")
	}
	if _, err := os.Stat(filepath.Join(dir, "extra-block.txt")); !os.IsNotExist(err) {
		t.Fatal("некорректный вызов Apply оставил файл на диске")
	}
}

func TestLastGoodAndPruneBackups(t *testing.T) {
	dir := t.TempDir()
	hosts := filepath.Join(dir, "hosts-home.txt")
	if err := os.WriteFile(hosts, []byte("dns.home.arpa  10.10.10.53\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := SaveLastGood(dir); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(hosts, []byte("broken  10.10.10.99\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	extra := filepath.Join(dir, "extra-block.txt")
	if err := os.WriteFile(extra, []byte("new.example\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	ok, err := RestoreLastGood(dir)
	if err != nil || !ok {
		t.Fatalf("RestoreLastGood: %v %v", ok, err)
	}
	got, _ := os.ReadFile(hosts)
	if string(got) != "dns.home.arpa  10.10.10.53\n" {
		t.Fatalf("не восстановлен hosts: %q", got)
	}
	if _, err := os.Stat(extra); !os.IsNotExist(err) {
		t.Fatal("лишний файл extra-block.txt не удалён при RestoreLastGood")
	}

	backupDir := filepath.Join(dir, ".mcp-backup")
	for i := 1; i <= 5; i++ {
		if err := os.WriteFile(filepath.Join(backupDir, "hosts-home.txt."+string(rune('0'+i))), []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := PruneBackups(dir, 2); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(backupDir)
	if err != nil {
		t.Fatal(err)
	}
	kept := 0
	for _, entry := range entries {
		if !entry.IsDir() && entry.Name() != "lock" {
			kept++
		}
	}
	if kept != 2 {
		t.Fatalf("ожидалось 2 копии после PruneBackups, получено %d", kept)
	}
}

func TestLastGoodSurvivesInterruptedRotation(t *testing.T) {
	dir := t.TempDir()
	hosts := filepath.Join(dir, "hosts-home.txt")
	writeHosts := func(value string) {
		t.Helper()
		if err := os.WriteFile(hosts, []byte(value), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	restoreHosts := func(want string) {
		t.Helper()
		ok, err := RestoreLastGood(dir)
		if err != nil || !ok {
			t.Fatalf("RestoreLastGood: %v %v", ok, err)
		}
		body, err := os.ReadFile(hosts)
		if err != nil || string(body) != want {
			t.Fatalf("восстановлены %q, ожидалось %q: %v", body, want, err)
		}
	}
	const old = "dns.home.arpa 10.10.10.53\n"
	const updated = "dns.home.arpa 10.10.10.54\n"
	writeHosts(old)
	if err := SaveLastGood(dir); err != nil {
		t.Fatal(err)
	}
	// Эмулируем прерывание между двумя переименованиями каталога снимка.
	active := filepath.Join(dir, ".mcp-backup", "last-good")
	if err := os.Rename(active, active+".previous"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(active+".tmp", 0o700); err != nil {
		t.Fatal(err)
	}
	writeHosts(updated)
	restoreHosts(old)

	writeHosts(updated)
	if err := SaveLastGood(dir); err != nil {
		t.Fatal(err)
	}
	writeHosts(old)
	restoreHosts(updated)
	if err := SaveLastGood(dir); err != nil {
		t.Fatal(err)
	}
	previous, err := os.ReadFile(filepath.Join(active+".previous", "hosts-home.txt"))
	if err != nil || string(previous) != updated {
		t.Fatalf("предыдущий снимок %q, ожидалось %q: %v", previous, updated, err)
	}
}
