package auth

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestTokenEqual(t *testing.T) {
	tok, err := FromString("placeholder-token")
	if err != nil {
		t.Fatal(err)
	}
	if !tok.Equal("placeholder-token") {
		t.Fatal("верный токен не принят")
	}
	if tok.Equal("placeholder-token-x") || tok.Equal("wrong") || tok.Equal("") || tok.Equal("placeholder-token ") {
		t.Fatal("неверный токен принят")
	}
	short, err := FromString("a")
	if err != nil {
		t.Fatal(err)
	}
	if short.Equal("ab") || short.Equal("b") {
		t.Fatal("токен другой длины или значения принят")
	}
	for _, bad := range []string{"", "  ", " secret", "secret "} {
		if _, err := FromString(bad); err == nil {
			t.Fatalf("недопустимый токен %q принят", bad)
		}
	}
	var disabled Token
	if disabled.Enabled() || disabled.Equal("anything") {
		t.Fatal("выключенный токен не должен совпадать")
	}
}

func TestLoadTokenFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "token")
	if err := os.WriteFile(path, []byte("from-file\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	tok, err := LoadToken("from-env", path)
	if err != nil {
		t.Fatal(err)
	}
	if !tok.Equal("from-file") || tok.Equal("from-env") {
		t.Fatal("файл токена должен иметь приоритет над окружением")
	}
	emptyPath := filepath.Join(dir, "empty")
	if err := os.WriteFile(emptyPath, []byte("\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadToken("", emptyPath); err == nil {
		t.Fatal("пустой файл токена принят")
	}
	if _, err := LoadToken("", dir); err == nil {
		t.Fatal("каталог принят вместо файла токена")
	}
	disabled, err := LoadToken("", "")
	if err != nil || disabled.Enabled() {
		t.Fatalf("пустая конфигурация: %+v %v", disabled, err)
	}
	if runtime.GOOS != "windows" {
		for _, mode := range []os.FileMode{0o644, 0o640, 0o602} {
			if err := os.Chmod(path, mode); err != nil {
				t.Fatal(err)
			}
			if _, err := LoadToken("", path); err == nil {
				t.Fatalf("файл с правами %o не должен приниматься", mode)
			}
			if err := CheckPrivateFileMode(path); err == nil {
				t.Fatalf("CheckPrivateFileMode принял %o", mode)
			}
		}
	}
}

func TestRejectInvalidHeaderToken(t *testing.T) {
	path := filepath.Join(t.TempDir(), "token")
	for _, secret := range []string{"one\ntwo", "one\rtwo", "one\x00two", "one\x7ftwo"} {
		if err := os.WriteFile(path, []byte(secret+"\r\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadToken("", path); err == nil {
			t.Error("file accepted an invalid HTTP header byte")
		}
		if _, err := LoadToken(secret, ""); err == nil {
			t.Error("environment accepted an invalid HTTP header byte")
		}
	}
}
