package runtime

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type checkFunc func(context.Context, string) error

func (f checkFunc) Check(ctx context.Context, dir string) error { return f(ctx, dir) }

func TestPreparedDeleteRechecksType(t *testing.T) {
	dir := t.TempDir()
	ctx := context.Background()
	const rel = "extra-block.txt"
	path := filepath.Join(dir, rel)
	prepared, err := PrepareChanges(ctx, dir, []Change{{Rel: rel, Delete: true}})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0o755); err != nil {
		t.Fatal(err)
	}
	applied, err := prepared.Apply(ctx, checkFunc(func(context.Context, string) error {
		t.Error("проверка запущена после конфликта типов")
		return nil
	}))
	if err == nil || len(applied) != 0 {
		t.Errorf("удаление принято: %v %v", applied, err)
	}
	if info, err := os.Lstat(path); err != nil || !info.IsDir() {
		t.Fatalf("каталог повреждён: %v", err)
	}
}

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

func TestApplyDoesNotPublishBeforeAllBackupsAreReady(t *testing.T) {
	dir := t.TempDir()
	hosts := filepath.Join(dir, "hosts-home.txt")
	if err := os.WriteFile(hosts, []byte("dns.home.arpa 10.10.10.53\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	original, err := os.Open(hosts)
	if err != nil {
		t.Fatal(err)
	}
	// Открытый исходный файл сохраняет его inode до проверки подмены.
	defer original.Close()
	info, err := original.Stat()
	if err != nil {
		t.Fatal(err)
	}
	ptr := "generated/ptr-home.txt"
	if err := os.MkdirAll(filepath.Join(dir, ptr), 0o755); err != nil {
		t.Fatal(err)
	}
	check := checkFunc(func(context.Context, string) error {
		t.Fatal("проверка запущена после ошибки резервного копирования")
		return nil
	})
	_, err = Apply(context.Background(), dir, check, []Change{
		{Rel: "hosts-home.txt", Data: []byte("dns.home.arpa 10.10.10.99\n")},
		{Rel: ptr, Data: []byte("fixture PTR\n")},
	})
	if err == nil || !strings.Contains(err.Error(), "ptr-home.txt") {
		t.Fatalf("ожидалась ошибка копирования PTR: %v", err)
	}
	after, err := os.Stat(hosts)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(info, after) {
		t.Fatal("hosts-home.txt был подменён до готовности копии PTR")
	}
}

func TestApplyRollsBackWhenCheckCompletesAfterCancellation(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "extra-block.txt")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	check := checkFunc(func(context.Context, string) error {
		cancel()
		return nil
	})
	_, err := Apply(ctx, dir, check, []Change{{Rel: "extra-block.txt", Data: []byte("ads.example\n")}})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("отмена проверки потеряна: %v", err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("неудачная запись оставила новый файл: %v", err)
	}
}

func TestApplyReportsFailedRollbackWithOriginalError(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "hosts-home.txt"), []byte("dns.home.arpa 10.10.10.53\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	checkErr := errors.New("отказ проверки")
	check := checkFunc(func(context.Context, string) error {
		backups, err := filepath.Glob(filepath.Join(dir, ".mcp-backup", "hosts-home.txt.*"))
		if err != nil || len(backups) != 1 {
			t.Fatalf("не найдена копия для эмуляции сбоя: %v %v", backups, err)
		}
		if err := os.Remove(backups[0]); err != nil {
			t.Fatal(err)
		}
		return checkErr
	})
	_, err := Apply(context.Background(), dir, check, []Change{{Rel: "hosts-home.txt", Data: []byte("dns.home.arpa 10.10.10.99\n")}})
	if !errors.Is(err, checkErr) || !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("ошибка должна сохранить отказ проверки и причину сбоя отката: %v", err)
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
	active := filepath.Join(dir, ".mcp-backup", lastGoodName)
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

type cancelAfterManifest struct {
	context.Context
	cancel context.CancelFunc
	path   string
}

func (c cancelAfterManifest) Err() error {
	if _, err := os.Stat(c.path); err == nil {
		c.cancel()
	}
	return c.Context.Err()
}

func TestFailedRotationRestoresBothVersions(t *testing.T) {
	dir := t.TempDir()
	active := filepath.Join(dir, ".mcp-backup", lastGoodName)
	previous := active + ".previous"
	for _, content := range []string{"first", "second"} {
		if err := os.WriteFile(filepath.Join(dir, "config.yaml"), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := SaveLastGood(dir); err != nil {
			t.Fatal(err)
		}
	}
	if err := rotateSnapshot(active+".missing", active, previous); err == nil {
		t.Fatal("не замечена ошибка публикации")
	}
	for root, want := range map[string]string{active: "second", previous: "first"} {
		if got, err := os.ReadFile(filepath.Join(root, "config.yaml")); err != nil || string(got) != want {
			t.Errorf("после ошибки публикации %s: %q, ожидалось %q, ошибка %v", root, got, want, err)
		}
	}
}

func TestFailedReplacementRestoresDamagedSnapshot(t *testing.T) {
	dir := t.TempDir()
	active := filepath.Join(dir, lastGoodName)
	if err := os.Mkdir(active, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(active, "config.yaml")
	if err := os.WriteFile(path, []byte("original"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := rotateSnapshot(filepath.Join(dir, "missing"), active, ""); err == nil {
		t.Fatal("публикация без подготовленного снимка принята")
	}
	if got, err := os.ReadFile(path); err != nil || string(got) != "original" {
		t.Fatalf("исходный снимок потерян: %q %v", got, err)
	}
}

func TestRotationPreservesValidPreviousAfterDamage(t *testing.T) {
	dir := t.TempDir()
	const rel = "config.yaml"
	write := func(path, data string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, version := range []string{"first", "second", "third"} {
		write(filepath.Join(dir, rel), version)
		if version == "third" {
			write(filepath.Join(dir, ".mcp-backup", lastGoodName, rel), "damaged")
		}
		if err := SaveLastGood(dir); err != nil {
			t.Fatal(err)
		}
	}
	for previous, want := range map[bool]string{true: "first", false: "third"} {
		files, err := LastGoodBackupsAt(dir, previous)
		if err != nil {
			t.Fatal(err)
		}
		if got, err := os.ReadFile(files[rel]); err != nil || string(got) != want {
			t.Fatalf("previous=%t: %q, ожидалось %q, ошибка %v", previous, got, want, err)
		}
	}
}

func TestCanceledPublicationKeepsBothSnapshots(t *testing.T) {
	dir := t.TempDir()
	active := filepath.Join(dir, ".mcp-backup", lastGoodName)
	path := filepath.Join(dir, "config.yaml")
	for _, content := range []string{"first", "second"} {
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := SaveLastGood(dir); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(path, []byte("third"), 0o600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	atPublication := cancelAfterManifest{ctx, cancel, filepath.Join(active+".tmp", manifestName)}
	if err := saveLastGood(atPublication, dir, ""); !errors.Is(err, context.Canceled) {
		t.Fatalf("ожидалась отмена публикации: %v", err)
	}
	for root, want := range map[string]string{active: "second", active + ".previous": "first"} {
		if got, err := os.ReadFile(filepath.Join(root, "config.yaml")); err != nil || string(got) != want {
			t.Errorf("снимок %s после отмены: %q, ожидалось %q, ошибка %v", root, got, want, err)
		}
	}
}

func TestLastGoodRejectsDamagedSnapshotBeforeChangingFiles(t *testing.T) {
	for _, damage := range []string{"missing file", "changed file", "missing manifest", "duplicate path", "extra document"} {
		t.Run(damage, func(t *testing.T) {
			dir := t.TempDir()
			write := func(path, contents string) {
				t.Helper()
				if err := os.WriteFile(path, []byte(contents), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			config := filepath.Join(dir, "config.yaml")
			hosts := filepath.Join(dir, "hosts-home.txt")
			extra := filepath.Join(dir, "extra-block.txt")
			write(config, "# confirmed\n")
			write(hosts, "dns.home.arpa 10.10.10.53\n")
			if err := SaveLastGood(dir); err != nil {
				t.Fatal(err)
			}
			copies, err := filepath.Glob(filepath.Join(dir, ".mcp-backup", "last-good*", "hosts-home.txt"))
			if err != nil || len(copies) != 1 {
				t.Fatalf("файл снимка: %v %v", copies, err)
			}
			switch damage {
			case "duplicate path", "extra document":
				path := filepath.Join(filepath.Dir(copies[0]), manifestName)
				data, err := os.ReadFile(path)
				if err != nil {
					t.Fatal(err)
				}
				if damage == "duplicate path" {
					write(path, `{"hosts-home\u002etxt":"absent",`+string(data[1:]))
				} else {
					write(path, string(data)+"{}")
				}
			case "missing file":
				if err := os.Remove(copies[0]); err != nil {
					t.Fatal(err)
				}
			case "changed file":
				write(copies[0], "dns.home.arpa 10.10.10.88\n")
			case "missing manifest":
				if err := os.Remove(filepath.Join(filepath.Dir(copies[0]), manifestName)); err != nil {
					t.Fatal(err)
				}
			}
			write(config, "# staged\n")
			write(hosts, "dns.home.arpa 10.10.10.54\n")
			write(extra, "staged.example\n")

			if _, err := RestoreLastGood(dir); err == nil {
				t.Errorf("повреждённый снимок принят")
			}
			for path, want := range map[string]string{config: "# staged\n", hosts: "dns.home.arpa 10.10.10.54\n", extra: "staged.example\n"} {
				if body, err := os.ReadFile(path); err != nil || string(body) != want {
					t.Errorf("изменился %s: %q %v", filepath.Base(path), body, err)
				}
			}
		})
	}
}

func TestEmptyLegacySnapshotPreservesConfig(t *testing.T) {
	for _, name := range []string{"last-good", "last-good.previous"} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			if err := os.MkdirAll(filepath.Join(dir, ".mcp-backup", name), 0o700); err != nil {
				t.Fatal(err)
			}
			path := filepath.Join(dir, "config.yaml")
			const original = "plugins: []\n"
			if err := os.WriteFile(path, []byte(original), 0o644); err != nil {
				t.Fatal(err)
			}
			if ok, err := RestoreLastGood(dir); ok || err == nil {
				t.Errorf("пустой снимок принят: %v %v", ok, err)
			}
			if got, err := os.ReadFile(path); err != nil || string(got) != original {
				t.Fatalf("конфигурация повреждена: %q %v", got, err)
			}
		})
	}
}

func TestPreviousSnapshotAfterMigration(t *testing.T) {
	dir := t.TempDir()
	legacy := filepath.Join(dir, ".mcp-backup", "last-good.previous")
	if err := os.MkdirAll(legacy, 0o700); err != nil {
		t.Fatal(err)
	}
	const rel = "config.yaml"
	if err := os.WriteFile(filepath.Join(legacy, rel), []byte("# legacy\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	check := func(want string) {
		t.Helper()
		files, err := LastGoodBackupsAt(dir, true)
		if err != nil {
			t.Fatal(err)
		}
		if want == "" {
			if files != nil {
				t.Fatal("после миграции выбран устаревший снимок")
			}
			return
		}
		if data, err := os.ReadFile(files[rel]); err != nil || string(data) != want {
			t.Fatalf("предыдущий снимок %q, ожидался %q: %v", data, want, err)
		}
	}
	check("# legacy\n")
	for _, version := range []string{"# first\n", "# second\n"} {
		if err := os.WriteFile(filepath.Join(dir, rel), []byte(version), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := SaveLastGood(dir); err != nil {
			t.Fatal(err)
		}
		if version == "# first\n" {
			check("")
		}
	}
	check("# first\n")
}

func TestLastGoodRestoresLegacySnapshot(t *testing.T) {
	dir := t.TempDir()
	legacy := filepath.Join(dir, ".mcp-backup", "last-good.previous")
	if err := os.MkdirAll(legacy, 0o700); err != nil {
		t.Fatal(err)
	}
	const previous = "dns.home.arpa 10.10.10.53\n"
	if err := os.WriteFile(filepath.Join(legacy, "hosts-home.txt"), []byte(previous), 0o644); err != nil {
		t.Fatal(err)
	}
	ok, err := RestoreLastGood(dir)
	if !ok || err != nil {
		t.Fatalf("RestoreLastGood: %v %v", ok, err)
	}
	if body, err := os.ReadFile(filepath.Join(dir, "hosts-home.txt")); err != nil || string(body) != previous {
		t.Fatalf("содержимое из прежнего формата снимка: %q %v", body, err)
	}
}

func TestLockRespectsContextCancel(t *testing.T) {
	dir := t.TempDir()
	_, unlock, err := Lock(context.Background(), dir, "")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_, _, err = Lock(ctx, dir, "")
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Lock не прервался по контексту: %v", err)
	}
}
