package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"io"
	"log/slog"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/tools"
)

func TestLoadTLSKeyPair(t *testing.T) {
	dir := t.TempDir()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "dns1.home.arpa"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	certPath := filepath.Join(dir, "cert.pem")
	keyPath := filepath.Join(dir, "key.pem")
	if err := os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}), 0o600); err != nil {
		t.Fatal(err)
	}

	if _, err := loadTLSKeyPair(certPath, keyPath); err != nil {
		t.Fatalf("loadTLSKeyPair: %v", err)
	}

	if _, err := loadTLSKeyPair(certPath, dir); err == nil {
		t.Fatal("каталог принят за ключ TLS")
	}

	bigKey := filepath.Join(dir, "big.pem")
	if err := os.WriteFile(bigKey, bytes.Repeat([]byte("A"), maxTLSKeyBytes+1), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadTLSKeyPair(certPath, bigKey); err == nil {
		t.Fatal("слишком большой файл ключа TLS принят")
	}
	if _, err := loadTLSKeyPair(dir, keyPath); err == nil {
		t.Fatal("каталог принят за сертификат TLS")
	}
	if _, err := loadTLSKeyPair(bigKey, keyPath); err == nil {
		t.Fatal("слишком большой файл сертификата TLS принят")
	}
}

func TestRunVersionSubcommand(t *testing.T) {
	origArgs := os.Args
	origStdout := os.Stdout
	defer func() {
		os.Args = origArgs
		os.Stdout = origStdout
	}()

	for _, flag := range []string{"version", "--version"} {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		os.Stdout = w
		os.Args = []string{"mosdns-mcp", flag}

		runErr := run(slog.New(slog.NewTextHandler(io.Discard, nil)))
		_ = w.Close()
		out, readErr := io.ReadAll(r)
		_ = r.Close()
		os.Stdout = origStdout

		if runErr != nil {
			t.Fatalf("run(%q) вернул ошибку: %v", flag, runErr)
		}
		if readErr != nil {
			t.Fatal(readErr)
		}
		want := "mosdns-mcp " + tools.Version
		if !strings.Contains(string(out), want) {
			t.Fatalf("ожидался вывод %q, получено %q", want, string(out))
		}
	}
}
