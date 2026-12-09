// Package config читает окружение MCP-сервера. Секреты в структуру попадают
// только как путь или как значение, которое процесс уже получил из окружения.
package config

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

// Config — параметры процесса mosdns-mcp.
type Config struct {
	Transport       string
	Listen          string
	SocketMode      os.FileMode
	ACL             string
	Token           string
	TokenFile       string
	TLSCert         string
	TLSKey          string
	Dir             string
	Ctl             string
	UpdateListsPath string
	APIURL          string
	MaintenanceLock string
}

// FromEnv собирает конфигурацию. Неизвестные значения не подставляются молча
// туда, где ошибка опаснее значения по умолчанию.
func FromEnv(getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	cfg := Config{
		Transport:       value(getenv, "MOSDNS_MCP_TRANSPORT", "stdio"),
		Listen:          value(getenv, "MOSDNS_MCP_LISTEN", "127.0.0.1:8765"),
		ACL:             value(getenv, "MOSDNS_MCP_ACL", "127.0.0.1/32,::1/128"),
		Token:           getenv("MOSDNS_MCP_TOKEN"),
		TokenFile:       getenv("MOSDNS_MCP_TOKEN_FILE"),
		TLSCert:         getenv("MOSDNS_MCP_TLS_CERT"),
		TLSKey:          getenv("MOSDNS_MCP_TLS_KEY"),
		Dir:             value(getenv, "MOSDNS_MCP_CONFIG_DIR", "/etc/mosdns"),
		Ctl:             value(getenv, "MOSDNS_MCP_CTL", "/usr/local/sbin/mosdns-ctl"),
		UpdateListsPath: value(getenv, "MOSDNS_MCP_UPDATE_LISTS", "/usr/local/sbin/mosdns-update-lists"),
		APIURL:          value(getenv, "MOSDNS_MCP_API_URL", "http://127.0.0.1:9099"),
		SocketMode:      0o660,
	}
	cfg.MaintenanceLock = getenv("MAINTENANCE_LOCK")
	if cfg.MaintenanceLock == "" && runtime.GOOS == "linux" {
		cfg.MaintenanceLock = "/run/mosdns-maintenance.flock"
	}
	if cfg.MaintenanceLock != "" && !filepath.IsAbs(cfg.MaintenanceLock) {
		return Config{}, fmt.Errorf("MAINTENANCE_LOCK должен быть абсолютным путём")
	}
	if raw := getenv("MOSDNS_MCP_SOCKET_MODE"); raw != "" {
		mode, err := strconv.ParseUint(raw, 8, 32)
		if err != nil || mode > 0o777 {
			return Config{}, fmt.Errorf("MOSDNS_MCP_SOCKET_MODE должен быть восьмеричным режимом, например 0660")
		}
		cfg.SocketMode = os.FileMode(mode)
	}
	return cfg, nil
}

// UnixSocket сообщает, что Listen — путь сокета, а не TCP-адрес.
func (c Config) UnixSocket() (string, bool) {
	listen := c.Listen
	switch {
	case strings.HasPrefix(listen, "unix://"):
		return strings.TrimPrefix(listen, "unix://"), true
	case strings.HasPrefix(listen, "/"):
		return listen, true
	default:
		return "", false
	}
}

// Validate проверяет сочетание транспорта, TLS и токена.
// tokenEnabled — токен уже прочитан из окружения или файла.
func (c Config) Validate(tokenEnabled bool) error {
	switch c.Transport {
	case "stdio", "http":
	default:
		return fmt.Errorf("MOSDNS_MCP_TRANSPORT должен быть stdio или http")
	}
	if c.Dir == "" {
		return fmt.Errorf("MOSDNS_MCP_CONFIG_DIR пустой")
	}
	if (c.TLSCert == "") != (c.TLSKey == "") {
		return fmt.Errorf("MOSDNS_MCP_TLS_CERT и MOSDNS_MCP_TLS_KEY задаются вместе")
	}
	if c.Transport == "stdio" {
		return nil
	}
	if path, ok := c.UnixSocket(); ok {
		if path == "" {
			return fmt.Errorf("пустой путь unix-сокета")
		}
		if c.SocketMode&0o002 != 0 {
			return fmt.Errorf("режим сокета %o доступен на запись остальным", c.SocketMode)
		}
		return nil
	}
	host, _, err := net.SplitHostPort(c.Listen)
	if err != nil {
		return fmt.Errorf("MOSDNS_MCP_LISTEN должен быть host:port или путём сокета")
	}
	if !tokenEnabled {
		return fmt.Errorf("TCP-слушатель %s требует bearer-токен (MOSDNS_MCP_TOKEN или MOSDNS_MCP_TOKEN_FILE)", c.Listen)
	}
	if !loopback(host) && c.TLSCert == "" {
		return fmt.Errorf("удалённый слушатель %s требует TLS: задайте MOSDNS_MCP_TLS_CERT и MOSDNS_MCP_TLS_KEY", c.Listen)
	}
	return nil
}

func loopback(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func value(getenv func(string) string, key, fallback string) string {
	if got := getenv(key); got != "" {
		return got
	}
	return fallback
}
