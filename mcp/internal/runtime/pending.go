package runtime

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

type pendingKey struct{}

// Pending удерживает блокировку публикации до подтверждения изменения или отката.
// Формат снимка читают mosdns-ctl recover и OpenRC.
type Pending struct {
	dir     string
	path    string
	lock    *os.File
	startup *os.File
	token   string
	backups map[string]string
}

// PublishPending сохраняет независимые от ротации резервных копий файлы до начала записи.
// Пустой path используется при работе без системных скриптов обслуживания.
func PublishPending(ctx context.Context, dir, path string, backups map[string]string) (context.Context, *Pending, error) {
	pending := &Pending{dir: dir, path: path, backups: backups}
	if err := ctx.Err(); err != nil {
		return ctx, nil, err
	}
	if path == "" || len(backups) == 0 {
		pending.path = ""
		return ctx, pending, nil
	}
	file, err := tryPublicationLock(path + ".flock")
	if err != nil {
		return ctx, nil, err
	}
	pending.lock = file
	pending.startup, err = tryPublicationLock(filepath.Join(dir, ".startup.flock"))
	if err != nil {
		pending.Close()
		return ctx, nil, fmt.Errorf("не удалось получить блокировку запуска mosdns: %w", err)
	}
	pending.token = rand.Text()
	if err := pending.publish(ctx, dir); err != nil {
		pending.Close()
		return ctx, nil, fmt.Errorf("не удалось подготовить снимок для восстановления: %w", err)
	}
	return context.WithValue(ctx, pendingKey{}, pending), pending, nil
}

func (p *Pending) publish(ctx context.Context, dir string) error {
	if _, err := os.Lstat(p.path); !errors.Is(err, os.ErrNotExist) {
		if err != nil {
			return err
		}
		return fmt.Errorf("уже существует снимок %s", p.path)
	}
	root := filepath.Dir(p.path)
	stage, err := os.MkdirTemp(root, ".mosdns-mcp-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	snapshot := make(map[string]string, len(p.backups))
	for i, rel := range slices.Sorted(maps.Keys(p.backups)) {
		if err := ctx.Err(); err != nil {
			return err
		}
		target, err := safePath(dir, rel)
		if err != nil {
			return err
		}
		index := strconv.Itoa(i + 1)
		if err := store.WriteAtomic(filepath.Join(stage, "path-"+index), []byte(target), 0o600); err != nil {
			return err
		}
		backup := p.backups[rel]
		if backup == "" {
			if err := store.WriteAtomic(filepath.Join(stage, "absent-"+index), nil, 0o600); err != nil {
				return err
			}
			snapshot[rel] = ""
		} else {
			name := "orig-" + index
			if err := store.CopyAtomic(filepath.Join(stage, name), backup); err != nil {
				return err
			}
			snapshot[rel] = filepath.Join(p.path, name)
		}
	}
	for name, data := range map[string]string{"count": strconv.Itoa(len(snapshot)) + "\n", ".switch": "", ".mcp": p.token} {
		if err := store.WriteAtomic(filepath.Join(stage, name), []byte(data), 0o600); err != nil {
			return err
		}
	}
	if err := syncPath(stage); err != nil {
		return err
	}
	if err := os.Rename(stage, p.path); err != nil {
		return err
	}
	p.backups = snapshot
	if err := syncPath(root); err != nil {
		return errors.Join(err, p.retire())
	}
	return nil
}

// Close освобождает блокировку. Незавершённый снимок остаётся доступен восстановлению.
func (p *Pending) Close() {
	p.AllowStartup()
	if p.lock != nil {
		_ = p.lock.Close()
	}
}

// AllowStartup закрывает блокировку записи файлов. Снимок всё ещё защищён от других публикаций.
func (p *Pending) AllowStartup() {
	if p.startup != nil {
		_ = p.startup.Close()
		p.startup = nil
	}
}

// Finish атомарно убирает снимок после подтверждения записи или восстановления.
func (p *Pending) Finish() error {
	if p.path == "" {
		return nil
	}
	if err := p.syncConfig(); err != nil {
		return err
	}
	if err := syncPath(filepath.Join(p.dir, ".mcp-backup")); err != nil {
		return err
	}
	if err := store.WriteAtomic(filepath.Join(p.path, ".accepted"), []byte(p.token), 0o600); err != nil {
		return err
	}
	if err := syncPath(p.path); err != nil {
		return err
	}
	return p.retire()
}

func (p *Pending) retire() error {
	retired := p.path + ".retired-" + p.token
	if err := os.Rename(p.path, retired); err != nil {
		return fmt.Errorf("не удалось убрать снимок %s: %w", p.path, err)
	}
	_ = os.RemoveAll(retired)
	return nil
}

// Restore закрывает разрешение на запуск mosdns, прежде чем восстанавливать файлы.
func (p *Pending) Restore(ctx context.Context) error {
	if p.path != "" {
		if p.startup == nil {
			startup, err := waitForStartup(context.WithoutCancel(ctx), filepath.Join(p.dir, ".startup.flock"))
			if err != nil {
				return err
			}
			defer startup.Close()
		}
		for _, name := range []string{".accepted", ".restart-ready"} {
			if err := os.Remove(filepath.Join(p.path, name)); err != nil && !os.IsNotExist(err) {
				return err
			}
		}
		if err := syncPath(p.path); err != nil {
			return err
		}
	}
	return Rollback(p.dir, p.backups)
}

func (p *Pending) syncConfig() error {
	dirs := map[string]struct{}{}
	for rel := range p.backups {
		path, err := safePath(p.dir, rel)
		if err != nil {
			return err
		}
		if err := syncPath(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		dirs[filepath.Dir(path)] = struct{}{}
	}
	for dir := range dirs {
		if err := syncPath(dir); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return syncPath(p.dir)
}

func syncPath(path string) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	return file.Sync()
}
