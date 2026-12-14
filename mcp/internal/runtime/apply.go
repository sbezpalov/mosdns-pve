// Package runtime записывает файлы конфигурации с копией, проверкой и откатом.
package runtime

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

// Change — новое содержимое файла или удаление файла относительно каталога mosdns.
type Change struct {
	Rel      string
	Data     []byte
	Delete   bool
	Verbatim bool // Восстановление снимка без изменения завершающего перевода строки.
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
	unlock, err := lockDir(ctx, dir)
	if err != nil {
		return nil, err
	}
	defer unlock()
	prepared, err := PrepareChanges(ctx, dir, changes)
	if err != nil {
		return nil, err
	}
	applied, err := prepared.Apply(ctx, check)
	if err != nil {
		return prepared.Backups, rollbackApplyError(dir, applied, err)
	}
	return prepared.Backups, nil
}

// PreparedChanges содержит проверенные пути и копии, сделанные до первой записи.
type PreparedChanges struct {
	Backups  map[string]string
	dir      string
	changes  []Change
	resolved []string
}

// PrepareChanges готовит копии под уже захваченной блокировкой каталога.
func PrepareChanges(ctx context.Context, dir string, changes []Change) (*PreparedChanges, error) {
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
			return nil, err
		}
		backup, err := store.Backup(dir, resolved[i])
		if err != nil {
			return nil, err
		}
		backups[change.Rel] = backup
	}
	return &PreparedChanges{Backups: backups, dir: dir, changes: changes, resolved: resolved}, nil
}

// Apply записывает подготовленные изменения и возвращает копии опубликованных файлов.
func (p *PreparedChanges) Apply(ctx context.Context, check Checker) (map[string]string, error) {
	if check == nil {
		return nil, fmt.Errorf("проверка конфигурации не настроена")
	}
	applied := make(map[string]string, len(p.changes))
	for i, change := range p.changes {
		if err := ctx.Err(); err != nil {
			return applied, err
		}
		path := p.resolved[i]
		if change.Delete {
			if err := store.Restore(path, ""); err != nil {
				return applied, err
			}
			applied[change.Rel] = p.Backups[change.Rel]
			continue
		}
		if err := store.EnsureConfigDir(filepath.Dir(path)); err != nil {
			return applied, err
		}
		data := change.Data
		if !change.Verbatim {
			data = ensureNewline(data)
		}
		if err := store.WriteAtomic(path, data, store.FileMode(path)); err != nil {
			return applied, err
		}
		applied[change.Rel] = p.Backups[change.Rel]
	}
	if err := ctx.Err(); err != nil {
		return applied, err
	}
	if err := check.Check(ctx, p.dir); err != nil {
		return applied, err
	}
	return applied, ctx.Err()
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
	releaseDir, err := lockDir(ctx, dir)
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
	if err := ctx.Err(); err != nil {
		releaseDir()
		return ctx, nil, err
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
	var failures []error
	for rel, backup := range backups {
		path, err := safePath(dir, rel)
		if err == nil {
			err = store.Restore(path, backup)
		}
		if err != nil {
			failures = append(failures, fmt.Errorf("%s: %w", rel, err))
		}
	}
	return errors.Join(failures...)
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
		"hosts-override.txt",
		"local-records.txt",
		"ptr-nets.txt",
		"local-zones.txt",
		"ad-zones.txt",
		"allow-domains.txt",
		"extra-allow.txt",
		"force-block.txt",
		"extra-block.txt",
		"extra-ru.txt",
		"conf.d/forward-local.yaml",
		"conf.d/forward-router.yaml",
		"conf.d/forward-foreign.yaml",
		"conf.d/forward-ad.yaml",
		"conf.d/aaaa-policy.yaml",
		"generated/hosts-node.txt",
		"generated/local-names.txt",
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
