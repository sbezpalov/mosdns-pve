package store

import (
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// EnsureConfigDir создаёт недостающие каталоги с режимом, доступным mosdns.
func EnsureConfigDir(path string) error {
	info, err := os.Stat(path)
	if err == nil {
		if !info.IsDir() {
			return fmt.Errorf("%s должен быть каталогом", path)
		}
		return nil
	}
	parent := filepath.Dir(path)
	if !os.IsNotExist(err) || parent == path {
		return err
	}
	if err := EnsureConfigDir(parent); err != nil {
		return err
	}
	if err := os.Mkdir(path, 0o755); err != nil {
		if os.IsExist(err) {
			if info, statErr := os.Stat(path); statErr == nil && info.IsDir() {
				return nil
			}
		}
		return err
	}
	info, err = os.Stat(path)
	if err != nil || info.Mode().Perm() == 0o755 {
		return err
	}
	if err := os.Chmod(path, info.Mode()&^os.ModePerm|0o755); err != nil {
		_ = os.Remove(path)
		return err
	}
	return nil
}

// WriteAtomic записывает файл в том же каталоге и публикует его через rename.
func WriteAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".mcp-write-*")
	if err != nil {
		return fmt.Errorf("временный файл для %s: %w", path, err)
	}
	tmp := f.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return fmt.Errorf("запись %s: %w", path, err)
	}
	if err := f.Chmod(mode); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return fmt.Errorf("публикация %s: %w", path, err)
	}
	cleanup = false
	return nil
}

// Backup копирует файл в dir/.mcp-backup с исходным режимом доступа.
// Если файла нет, путь копии пустой.
func Backup(dir, path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return "", nil
		}
		return "", err
	}
	backupDir := filepath.Join(dir, ".mcp-backup")
	if err := os.MkdirAll(backupDir, 0o700); err != nil {
		return "", err
	}
	name := fmt.Sprintf("%s.%d", filepath.Base(path), time.Now().UnixNano())
	dest := filepath.Join(backupDir, name)
	info, err := os.Stat(path)
	mode := os.FileMode(0o644)
	if err == nil {
		mode = info.Mode().Perm()
	}
	if err := WriteAtomic(dest, data, mode); err != nil {
		return "", fmt.Errorf("копия %s: %w", path, err)
	}
	return dest, nil
}

// Restore возвращает файл из копии. Пустая копия значит, что файла раньше не было.
func Restore(path, backup string) error {
	if backup == "" {
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	}
	data, err := os.ReadFile(backup)
	if err != nil {
		return fmt.Errorf("чтение копии %s: %w", backup, err)
	}
	info, err := os.Stat(backup)
	mode := os.FileMode(0o644)
	if err == nil {
		mode = info.Mode().Perm()
	}
	if err := EnsureConfigDir(filepath.Dir(path)); err != nil {
		return err
	}
	return WriteAtomic(path, data, mode)
}

// FileMode сохраняет текущий режим или 0644 для нового файла.
func FileMode(path string) os.FileMode {
	info, err := os.Stat(path)
	if err != nil {
		return 0o644
	}
	return info.Mode().Perm()
}
