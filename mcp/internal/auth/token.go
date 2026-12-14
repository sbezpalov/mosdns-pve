package auth

import (
	"crypto/sha256"
	"crypto/subtle"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
)

const maxTokenFileBytes = 64 * 1024

// Token — секрет MCP. Нулевое значение означает, что проверка токена выключена.
type Token struct {
	sum [sha256.Size]byte
	set bool
}

// Equal сравнивает предъявленный секрет с сохранённым.
// Сравниваются SHA-256, поэтому длина секрета не даёт короткого пути.
func (t Token) Equal(presented string) bool {
	if !t.set {
		return false
	}
	sum := sha256.Sum256([]byte(presented))
	return subtle.ConstantTimeCompare(t.sum[:], sum[:]) == 1
}

// Enabled сообщает, задан ли токен.
func (t Token) Enabled() bool { return t.set }

// FromString строит токен из уже прочитанного секрета.
func FromString(secret string) (Token, error) {
	trimmed := strings.TrimSpace(secret)
	if trimmed == "" {
		return Token{}, fmt.Errorf("токен пустой")
	}
	if trimmed != secret {
		return Token{}, fmt.Errorf("токен не должен начинаться или заканчиваться пробелом")
	}
	for i := 0; i < len(secret); i++ {
		if b := secret[i]; (b < 0x20 && b != '\t') || b == 0x7f {
			return Token{}, fmt.Errorf("токен содержит недопустимый символ заголовка HTTP")
		}
	}
	return Token{sum: sha256.Sum256([]byte(secret)), set: true}, nil
}

// CheckPrivateFileInfo проверяет, что дескриптор — обычный файл без прав для группы и остальных.
func CheckPrivateFileInfo(info os.FileInfo, path string) error {
	if !info.Mode().IsRegular() {
		return fmt.Errorf("файл %s должен быть обычным файлом", path)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm()&0o077 != 0 {
		return fmt.Errorf("файл %s доступен группе или остальным; нужен режим 0600", path)
	}
	return nil
}

// CheckPrivateFileMode проверяет права доступа к приватному файлу (токен, ключ TLS).
func CheckPrivateFileMode(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return fmt.Errorf("файл %s: %w", path, err)
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return fmt.Errorf("файл %s: %w", path, err)
	}
	return CheckPrivateFileInfo(info, path)
}

// LoadToken читает токен из файла или из значения окружения.
// Файл имеет приоритет. Пустые оба источника — токен не требуется.
// Файл должен быть обычным файлом с доступом только для владельца (0600/0400).
func LoadToken(envValue, path string) (Token, error) {
	if path != "" {
		f, err := os.Open(path)
		if err != nil {
			return Token{}, fmt.Errorf("файл токена: %w", err)
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil {
			return Token{}, fmt.Errorf("файл токена: %w", err)
		}
		if err := CheckPrivateFileInfo(info, path); err != nil {
			return Token{}, err
		}
		raw, err := io.ReadAll(io.LimitReader(f, maxTokenFileBytes+1))
		if err != nil {
			return Token{}, fmt.Errorf("файл токена: %w", err)
		}
		if len(raw) > maxTokenFileBytes {
			return Token{}, fmt.Errorf("файл токена %s превышает %d байт", path, maxTokenFileBytes)
		}
		secret := strings.TrimRight(string(raw), "\r\n")
		if secret == "" {
			return Token{}, fmt.Errorf("файл токена пустой")
		}
		return FromString(secret)
	}
	if envValue == "" {
		return Token{}, nil
	}
	return FromString(envValue)
}
