package runtime

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

const (
	lastGoodName   = "last-good.v1"
	manifestName   = "manifest.json"
	snapshotAbsent = "absent"
)

// SaveLastGood сохраняет снимок подтверждённой конфигурации с SHA-256 и списком отсутствующих файлов.
// Вызывающий удерживает блокировку каталога до завершения ротации снимков.
func SaveLastGood(dir string) error {
	return saveLastGood(context.Background(), dir, "")
}

// SaveLastGood записывает маркер вместе со снимком: его публикация подтверждает перезапуск.
func (p *Pending) SaveLastGood(ctx context.Context) error {
	if p.path != "" {
		if err := p.syncConfig(); err != nil {
			return err
		}
	}
	return saveLastGood(ctx, p.dir, p.token)
}

func saveLastGood(ctx context.Context, dir, token string) error {
	backupRoot := filepath.Join(dir, ".mcp-backup")
	if err := os.MkdirAll(backupRoot, 0o700); err != nil {
		return err
	}
	final := filepath.Join(backupRoot, lastGoodName)
	previous := final + ".previous"
	staging := final + ".tmp"
	if err := os.RemoveAll(staging); err != nil {
		return err
	}
	if err := os.Mkdir(staging, 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(staging)

	manifest := make(map[string]string)
	for _, rel := range Editable() {
		if err := ctx.Err(); err != nil {
			return err
		}
		src, err := safePath(dir, rel)
		if err != nil {
			return err
		}
		info, err := os.Lstat(src)
		if os.IsNotExist(err) {
			manifest[rel] = snapshotAbsent
			continue
		}
		if err != nil {
			return err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%s не должен быть символической ссылкой", src)
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("%s должен быть обычным файлом", src)
		}
		dst := filepath.Join(staging, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		if err := store.CopyAtomic(dst, src); err != nil {
			return err
		}
		digest, err := snapshotDigest(dst)
		if err != nil {
			return err
		}
		manifest[rel] = digest
	}
	data, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	if err := store.WriteAtomic(filepath.Join(staging, manifestName), data, 0o600); err != nil {
		return err
	}
	if token != "" {
		if err := store.WriteAtomic(filepath.Join(staging, "transaction-id"), []byte(token), 0o600); err != nil {
			return err
		}
		for _, dir := range []string{filepath.Join(staging, "conf.d"), filepath.Join(staging, "generated"), staging} {
			if err := syncPath(dir); err != nil && !os.IsNotExist(err) {
				return err
			}
		}
	}
	if info, err := os.Lstat(final); err == nil {
		if !info.IsDir() {
			return fmt.Errorf("снимок %s должен быть каталогом", final)
		}
		if _, err := snapshotBackups(final, true); err != nil {
			var pathErr *os.PathError
			if errors.As(err, &pathErr) && !errors.Is(err, os.ErrNotExist) {
				return fmt.Errorf("проверка снимка перед ротацией: %w", err)
			}
			// Не вытесняем предыдущий снимок повреждённым.
			if err := ctx.Err(); err != nil {
				return err
			}
			return rotateSnapshot(staging, final, "")
		}
		// После начала ротации доводим публикацию до конца даже при отмене запроса.
		if err := ctx.Err(); err != nil {
			return err
		}
		return rotateSnapshot(staging, final, previous)
	} else if !os.IsNotExist(err) {
		return err
	} else if err := ctx.Err(); err != nil {
		return err
	}
	return os.Rename(staging, final)
}

// rotateSnapshot освобождает место для новой версии, сохраняя вытесненный
// каталог до успешного переименования. Пустой previous исключает из ротации
// повреждённую текущую версию и оставляет предыдущую на месте.
func rotateSnapshot(staging, final, previous string) error {
	displaced := previous
	if displaced == "" {
		displaced = final
	}
	tmp, err := os.MkdirTemp(filepath.Dir(final), ".rotation-")
	if err != nil {
		return err
	}
	old := filepath.Join(tmp, lastGoodName)
	moved := true
	if err := os.Rename(displaced, old); err != nil {
		if previous == "" || !os.IsNotExist(err) {
			return errors.Join(err, os.Remove(tmp))
		}
		moved = false
	}
	restore := func(err error) error {
		if moved {
			if restoreErr := os.Rename(old, displaced); restoreErr != nil {
				return errors.Join(err, restoreErr)
			}
		}
		return errors.Join(err, os.Remove(tmp))
	}
	if previous != "" {
		if err := os.Rename(final, previous); err != nil {
			return restore(err)
		}
	}
	if err := os.Rename(staging, final); err != nil {
		if previous != "" {
			if restoreErr := os.Rename(previous, final); restoreErr != nil {
				return errors.Join(err, restoreErr)
			}
		}
		return restore(err)
	}
	_ = os.RemoveAll(tmp)
	return nil
}

// RestoreLastGood проверяет снимок целиком до подмены файлов конфигурации.
// Возвращает false без ошибки, если подтверждённого снимка ещё нет.
func RestoreLastGood(dir string) (bool, error) {
	backups, err := LastGoodBackups(dir)
	if err != nil || backups == nil {
		return false, err
	}
	return true, Rollback(dir, backups)
}

// LastGoodBackups проверяет снимок и возвращает пути копий, не меняя файлы конфигурации.
func LastGoodBackups(dir string) (map[string]string, error) {
	return LastGoodBackupsAt(dir, false)
}

// LastGoodBackupsAt проверяет текущий (previous=false) или предыдущий (previous=true) снимок.
func LastGoodBackupsAt(dir string, previous bool) (map[string]string, error) {
	backupRoot := filepath.Join(dir, ".mcp-backup")
	names := []string{lastGoodName, lastGoodName + ".previous", "last-good", "last-good.previous"}
	if previous {
		names = []string{lastGoodName + ".previous"}
		// После миграции старый previous уже не предшествует текущему снимку.
		if _, err := os.Lstat(filepath.Join(backupRoot, lastGoodName)); os.IsNotExist(err) {
			names = append(names, "last-good.previous")
		} else if err != nil {
			return nil, err
		}
	}
	for _, name := range names {
		snapshot := filepath.Join(backupRoot, name)
		info, err := os.Lstat(snapshot)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if !info.IsDir() {
			return nil, fmt.Errorf("снимок %s должен быть каталогом", snapshot)
		}
		versioned := name == lastGoodName || name == lastGoodName+".previous"
		backups, err := snapshotBackups(snapshot, versioned)
		if err != nil {
			return nil, fmt.Errorf("снимок %s повреждён: %w", snapshot, err)
		}
		return backups, nil
	}
	return nil, nil
}

// parseManifest проверяет имена до записи в map, иначе последний ключ скрывает предыдущий.
func parseManifest(data []byte) (map[string]string, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return nil, fmt.Errorf("manifest.json должен содержать объект JSON")
	}
	files := make(map[string]string)
	for dec.More() {
		token, err := dec.Token()
		if err != nil {
			return nil, err
		}
		name, ok := token.(string)
		if !ok {
			return nil, fmt.Errorf("неверное имя файла в manifest.json")
		}
		if _, exists := files[name]; exists {
			return nil, fmt.Errorf("повтор файла %q в manifest.json", name)
		}
		value, err := dec.Token()
		if err != nil {
			return nil, err
		}
		digest, ok := value.(string)
		if !ok {
			return nil, fmt.Errorf("неверное значение для %q в manifest.json", name)
		}
		files[name] = digest
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return nil, fmt.Errorf("объект в manifest.json не завершён")
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("лишние данные в manifest.json")
	}
	return files, nil
}

func snapshotBackups(snapshot string, versioned bool) (map[string]string, error) {
	rels := Editable()
	var manifest map[string]string
	if versioned {
		path := filepath.Join(snapshot, manifestName)
		info, err := os.Lstat(path)
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			return nil, fmt.Errorf("%s должен быть обычным файлом", manifestName)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		manifest, err = parseManifest(data)
		if err != nil {
			return nil, err
		}
		if len(manifest) != len(rels) {
			return nil, fmt.Errorf("перечень файлов в manifest.json неполный или содержит лишние записи")
		}
	}

	backups := make(map[string]string, len(rels))
	hasFiles := false
	for _, rel := range rels {
		digest, listed := manifest[rel]
		if versioned && !listed {
			return nil, fmt.Errorf("%s отсутствует в manifest.json", rel)
		}
		path := filepath.Join(snapshot, filepath.FromSlash(rel))
		info, err := os.Lstat(path)
		if os.IsNotExist(err) && (!versioned || digest == snapshotAbsent) {
			backups[rel] = ""
			continue
		}
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			return nil, fmt.Errorf("%s должен быть обычным файлом", rel)
		}
		if versioned {
			actual, err := snapshotDigest(path)
			if err != nil {
				return nil, err
			}
			if actual != digest {
				return nil, fmt.Errorf("SHA-256 файла %s не совпадает с manifest.json", rel)
			}
		}
		backups[rel] = path
		hasFiles = true
	}
	if !versioned && !hasFiles {
		return nil, fmt.Errorf("в снимке прежнего формата нет ни одного файла конфигурации")
	}
	return backups, nil
}

func snapshotDigest(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}
