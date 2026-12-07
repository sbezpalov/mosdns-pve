// Package runtime записывает файлы конфигурации с копией, проверкой и откатом.
package runtime

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

// Change — новое содержимое файла относительно каталога mosdns.
type Change struct {
	Rel  string
	Data []byte
}

// Checker запускает пробную конфигурацию. В комплекте это mosdns-ctl check.
type Checker interface {
	Check(ctx context.Context, dir string) error
}

// Reloader перезапускает службу. В комплекте это mosdns-ctl reload.
type Reloader interface {
	Reload(ctx context.Context) error
}

// Apply записывает файлы атомарно, затем вызывает проверку.
// При ошибке проверки или записи уже изменённые файлы возвращаются из копий.
func Apply(ctx context.Context, dir string, check Checker, changes []Change) (map[string]string, error) {
	unlock, err := lockDir(dir)
	if err != nil {
		return nil, err
	}
	defer unlock()
	return ApplyLocked(ctx, dir, check, changes)
}

// ApplyLocked готовит резервные копии до первой записи без повторного захвата блокировки.
// Вызывающий обязан удерживать блокировку этого каталога.
func ApplyLocked(ctx context.Context, dir string, check Checker, changes []Change) (map[string]string, error) {
	if check == nil {
		return nil, fmt.Errorf("проверка конфигурации не настроена")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	resolved := make([]string, len(changes))
	seen := make(map[string]struct{}, len(changes))
	for i, change := range changes {
		path, err := safePath(dir, change.Rel)
		if err != nil {
			return nil, err
		}
		if _, dup := seen[path]; dup {
			return nil, fmt.Errorf("повторяющийся файл %q в одном изменении", change.Rel)
		}
		seen[path] = struct{}{}
		resolved[i] = path
	}

	backups := make(map[string]string, len(changes))
	for i, change := range changes {
		if err := ctx.Err(); err != nil {
			return backups, err
		}
		backup, err := store.Backup(dir, resolved[i])
		if err != nil {
			return backups, err
		}
		backups[change.Rel] = backup
	}

	applied := make(map[string]string, len(changes))
	for i, change := range changes {
		if err := ctx.Err(); err != nil {
			return backups, rollbackApplyError(dir, applied, err)
		}
		path := resolved[i]
		if err := store.EnsureConfigDir(filepath.Dir(path)); err != nil {
			return backups, rollbackApplyError(dir, applied, err)
		}
		if err := store.WriteAtomic(path, ensureNewline(change.Data), store.FileMode(path)); err != nil {
			return backups, rollbackApplyError(dir, applied, err)
		}
		applied[change.Rel] = backups[change.Rel]
	}
	if err := ctx.Err(); err != nil {
		return backups, rollbackApplyError(dir, applied, err)
	}
	if err := check.Check(ctx, dir); err != nil {
		return backups, rollbackApplyError(dir, applied, err)
	}
	if err := ctx.Err(); err != nil {
		return backups, rollbackApplyError(dir, applied, err)
	}
	return backups, nil
}

func rollbackApplyError(dir string, applied map[string]string, cause error) error {
	if len(applied) == 0 {
		return cause
	}
	if err := Rollback(dir, applied); err != nil {
		return fmt.Errorf("%w; откат не удался: %w", cause, err)
	}
	return fmt.Errorf("%w; файлы возвращены из копии", cause)
}

type ctlLockKey struct{}

// Lock удерживает блокировку каталога и общую блокировку обслуживания на время правки или reload.
func Lock(ctx context.Context, dir, maintenance string) (context.Context, func(), error) {
	if err := ctx.Err(); err != nil {
		return ctx, nil, err
	}
	releaseDir, err := lockDir(dir)
	if err != nil {
		return ctx, nil, err
	}
	if maintenance == "" {
		return ctx, releaseDir, nil
	}
	backupDir, err := filepath.Abs(filepath.Join(dir, ".mcp-backup"))
	if err != nil {
		releaseDir()
		return ctx, nil, err
	}
	ctlLock := filepath.Join(backupDir, "mosdns-ctl.lock")
	if path := filepath.Clean(maintenance); path == ctlLock || path == filepath.Join(backupDir, "lock") {
		releaseDir()
		return ctx, nil, fmt.Errorf("общая блокировка обслуживания должна отличаться от внутренних блокировок MCP")
	}
	releaseMaintenance, err := tryMaintenanceLock(maintenance)
	if err != nil {
		releaseDir()
		return ctx, nil, err
	}
	// mosdns-ctl проверяет и перезапускает службу внутри уже защищённой операции.
	ctx = context.WithValue(ctx, ctlLockKey{}, ctlLock)
	return ctx, func() {
		releaseMaintenance()
		releaseDir()
	}, nil
}

// BackupFiles копирует перечисленные файлы, не меняя их и не беря блокировку.
func BackupFiles(dir string, rels []string) (map[string]string, error) {
	backups := make(map[string]string, len(rels))
	for _, rel := range rels {
		path, err := safePath(dir, rel)
		if err != nil {
			return nil, err
		}
		backup, err := store.Backup(dir, path)
		if err != nil {
			return backups, err
		}
		backups[rel] = backup
	}
	return backups, nil
}

// Rollback возвращает файлы из копий Snapshot или Apply.
func Rollback(dir string, backups map[string]string) error {
	var first error
	for rel, backup := range backups {
		path, err := safePath(dir, rel)
		if err != nil {
			return err
		}
		if err := store.Restore(path, backup); err != nil && first == nil {
			first = fmt.Errorf("%s: %w", rel, err)
		}
	}
	return first
}

// SaveLastGood сохраняет снимок подтверждённой рабочей конфигурации в .mcp-backup/last-good.
// Вызывающий удерживает блокировку каталога до завершения ротации снимков.
func SaveLastGood(dir string) error {
	backupRoot := filepath.Join(dir, ".mcp-backup")
	if err := os.MkdirAll(backupRoot, 0o700); err != nil {
		return err
	}
	staging := filepath.Join(backupRoot, "last-good.tmp")
	final := filepath.Join(backupRoot, "last-good")
	previous := final + ".previous"
	if err := os.RemoveAll(staging); err != nil {
		return err
	}
	if err := os.Mkdir(staging, 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(staging)
	for _, rel := range Editable() {
		src, err := safePath(dir, rel)
		if err != nil {
			return err
		}
		if _, err := os.Stat(src); err != nil {
			if os.IsNotExist(err) {
				continue
			}
			return err
		}
		dst := filepath.Join(staging, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		if err := store.CopyAtomic(dst, src); err != nil {
			return err
		}
	}
	if info, err := os.Lstat(final); err == nil {
		if !info.IsDir() {
			return fmt.Errorf("снимок %s должен быть каталогом", final)
		}
		if err := os.RemoveAll(previous); err != nil {
			return err
		}
		if err := os.Rename(final, previous); err != nil {
			return err
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	return os.Rename(staging, final)
}

// RestoreLastGood восстанавливает последнюю подтверждённую конфигурацию из .mcp-backup/last-good.
// Если ротация прервалась, снимок сохраняется в .mcp-backup/last-good.previous.
// Возвращает false, если подтверждённого снимка ещё нет.
func RestoreLastGood(dir string) (bool, error) {
	final := filepath.Join(dir, ".mcp-backup", "last-good")
	info, err := os.Lstat(final)
	if os.IsNotExist(err) {
		final += ".previous"
		info, err = os.Lstat(final)
	}
	if err != nil {
		if os.IsNotExist(err) {
			return false, nil
		}
		return false, err
	}
	if !info.IsDir() {
		return false, nil
	}
	var first error
	for _, rel := range Editable() {
		target, err := safePath(dir, rel)
		if err != nil {
			return true, err
		}
		src := filepath.Join(final, filepath.FromSlash(rel))
		if _, err := os.Stat(src); os.IsNotExist(err) {
			if rerr := os.Remove(target); rerr != nil && !os.IsNotExist(rerr) && first == nil {
				first = fmt.Errorf("%s: %w", rel, rerr)
			}
			continue
		}
		if rerr := store.Restore(target, src); rerr != nil && first == nil {
			first = fmt.Errorf("%s: %w", rel, rerr)
		}
	}
	return true, first
}

// PruneBackups удаляет старые резервные копии в .mcp-backup, оставляя не более keepPerFile на файл.
func PruneBackups(dir string, keepPerFile int) error {
	if keepPerFile <= 0 {
		return nil
	}
	backupDir := filepath.Join(dir, ".mcp-backup")
	entries, err := os.ReadDir(backupDir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	type backupItem struct {
		name string
		ts   int64
	}
	groups := make(map[string][]backupItem)
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		dot := strings.LastIndexByte(name, '.')
		if dot <= 0 || dot == len(name)-1 {
			continue
		}
		ts, err := strconv.ParseInt(name[dot+1:], 10, 64)
		if err != nil {
			continue
		}
		base := name[:dot]
		groups[base] = append(groups[base], backupItem{name: name, ts: ts})
	}
	for _, items := range groups {
		if len(items) <= keepPerFile {
			continue
		}
		sort.Slice(items, func(i, j int) bool {
			if items[i].ts != items[j].ts {
				return items[i].ts < items[j].ts
			}
			return items[i].name < items[j].name
		})
		for _, old := range items[:len(items)-keepPerFile] {
			_ = os.Remove(filepath.Join(backupDir, old.name))
		}
	}
	return nil
}

// Editable — файлы, которые инструменты и reload умеют вернуть из копии.
func Editable() []string {
	return []string{
		"config.yaml",
		"hosts-home.txt",
		"ptr-nets.txt",
		"local-zones.txt",
		"ad-zones.txt",
		"allow-domains.txt",
		"force-block.txt",
		"extra-block.txt",
		"extra-ru.txt",
		"conf.d/forward-local.yaml",
		"conf.d/forward-foreign.yaml",
		"conf.d/forward-ad.yaml",
		"conf.d/aaaa-policy.yaml",
		"generated/ptr-home.txt",
	}
}

func safePath(dir, rel string) (string, error) {
	if rel == "" || filepath.IsAbs(rel) || strings.Contains(rel, "..") {
		return "", fmt.Errorf("недопустимый путь %q", rel)
	}
	root, err := filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	path := filepath.Join(root, rel)
	parent := root + string(os.PathSeparator)
	if !strings.HasPrefix(path, parent) {
		return "", fmt.Errorf("путь %s выходит за каталог конфигурации", rel)
	}
	return path, nil
}

func ensureNewline(data []byte) []byte {
	if len(data) == 0 || data[len(data)-1] == '\n' {
		return data
	}
	return append(append([]byte{}, data...), '\n')
}
