package store

import (
	"fmt"
	"io"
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

// checkRegularFile убеждается по Lstat, что существующий путь не ссылка и является обычным файлом.
func checkRegularPath(path string) (os.FileInfo, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("%s не должен быть символической ссылкой", path)
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s должен быть обычным файлом", path)
	}
	return info, nil
}

// WriteAtomic публикует файл через rename и сохраняет владельца существующего файла на Unix.
func WriteAtomic(path string, data []byte, mode os.FileMode) error {
	info, err := checkRegularPath(path)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	return writeAtomic(path, data, mode, info)
}

func writeAtomic(path string, data []byte, mode os.FileMode, source os.FileInfo) error {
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
	if source != nil {
		if err := preserveOwnership(f, source); err != nil {
			_ = f.Close()
			return fmt.Errorf("владелец и группа %s: %w", path, err)
		}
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

// CopyAtomic копирует содержимое, режим доступа, владельца и группу файла на Unix.
func CopyAtomic(path, source string) error {
	if _, err := checkRegularPath(source); err != nil {
		return err
	}
	if _, err := checkRegularPath(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	f, err := os.Open(source)
	if err != nil {
		return err
	}
	defer f.Close()
	return copyOpenFile(path, f)
}

func copyOpenFile(path string, source *os.File) error {
	info, err := source.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("%s должен быть обычным файлом", source.Name())
	}
	data, err := io.ReadAll(source)
	if err != nil {
		return err
	}
	return writeAtomic(path, data, info.Mode().Perm(), info)
}

// Backup копирует файл в dir/.mcp-backup с исходным режимом доступа.
// Если файла нет, путь копии пустой.
func Backup(dir, path string) (string, error) {
	if _, err := checkRegularPath(path); err != nil {
		if os.IsNotExist(err) {
			return "", nil
		}
		return "", err
	}
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return "", nil
		}
		return "", err
	}
	defer f.Close()
	backupDir := filepath.Join(dir, ".mcp-backup")
	if err := os.MkdirAll(backupDir, 0o700); err != nil {
		return "", err
	}
	name := fmt.Sprintf("%s.%d", filepath.Base(path), time.Now().UnixNano())
	dest := filepath.Join(backupDir, name)
	if err := copyOpenFile(dest, f); err != nil {
		return "", fmt.Errorf("копия %s: %w", path, err)
	}
	return dest, nil
}

// Restore возвращает файл из копии. Пустая копия значит, что файла раньше не было.
func Restore(path, backup string) error {
	if backup == "" {
		if _, err := checkRegularPath(path); err != nil {
			if os.IsNotExist(err) {
				return nil
			}
			return err
		}
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	}
	if _, err := checkRegularPath(backup); err != nil {
		return fmt.Errorf("копия %s: %w", backup, err)
	}
	if _, err := checkRegularPath(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	f, err := os.Open(backup)
	if err != nil {
		return fmt.Errorf("чтение копии %s: %w", backup, err)
	}
	defer f.Close()
	if err := EnsureConfigDir(filepath.Dir(path)); err != nil {
		return err
	}
	return copyOpenFile(path, f)
}

// FileMode сохраняет текущий режим или 0644 для нового файла.
func FileMode(path string) os.FileMode {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() {
		return 0o644
	}
	return info.Mode().Perm()
}
