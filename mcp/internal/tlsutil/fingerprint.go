// Package tlsutil печатает отпечаток самоподписанного сертификата MCP.
package tlsutil

import (
	"crypto/sha256"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"os"
	"strings"
)

const maxCertificateBytes = 1 << 20

// ReadCertificatePEM применяет один лимит при запуске сервера и выводе отпечатка.
func ReadCertificatePEM(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("сертификат TLS %s должен быть обычным файлом", path)
	}
	raw, err := io.ReadAll(io.LimitReader(f, maxCertificateBytes+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > maxCertificateBytes {
		return nil, fmt.Errorf("сертификат TLS %s превышает %d байт", path, maxCertificateBytes)
	}
	return raw, nil
}

// SHA256Fingerprint возвращает отпечаток в виде AA:BB:..., как
// `openssl x509 -fingerprint -sha256`: хэш DER-сертификата.
func SHA256Fingerprint(path string) (string, error) {
	raw, err := ReadCertificatePEM(path)
	if err != nil {
		return "", err
	}
	block, _ := pem.Decode(raw)
	if block == nil || block.Type != "CERTIFICATE" {
		return "", fmt.Errorf("в %s нет PEM-сертификата", path)
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(cert.Raw)
	parts := make([]string, len(sum))
	for i, b := range sum {
		parts[i] = fmt.Sprintf("%02X", b)
	}
	return strings.Join(parts, ":"), nil
}
