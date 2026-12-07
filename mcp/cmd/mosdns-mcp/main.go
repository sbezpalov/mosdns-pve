// Command mosdns-mcp — MCP-сервер для mosdns на гостевой Alpine.
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/auth"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/config"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/mosdnsapi"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/runtime"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/tlsutil"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/tools"
)

func main() {
	logger := slog.New(slog.NewTextHandler(os.Stderr, nil))
	if err := run(logger); err != nil {
		logger.Error("остановка", "err", err)
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	switch {
	case len(os.Args) == 2 && os.Args[1] == "fingerprint":
		return fmt.Errorf("использование: mosdns-mcp fingerprint <файл-сертификата.pem>")
	case len(os.Args) >= 2 && os.Args[1] == "fingerprint":
		return fingerprint(os.Args[2:])
	case len(os.Args) == 1 || (len(os.Args) == 2 && os.Args[1] == "serve"):
	default:
		return fmt.Errorf("использование: mosdns-mcp [serve] | mosdns-mcp fingerprint <файл-сертификата.pem>")
	}
	cfg, err := config.FromEnv(os.Getenv)
	if err != nil {
		return err
	}
	token, err := auth.LoadToken(cfg.Token, cfg.TokenFile)
	if err != nil {
		return err
	}
	if err := cfg.Validate(token.Enabled()); err != nil {
		return err
	}
	if _, err := mosdnsapi.ParseBase(cfg.APIURL); err != nil {
		return err
	}
	info, err := os.Stat(cfg.Dir)
	if err != nil || !info.IsDir() {
		return fmt.Errorf("каталог конфигурации %s недоступен", cfg.Dir)
	}
	acl, err := auth.ParseACL(cfg.ACL)
	if err != nil {
		return err
	}

	command := runtime.Command{Path: cfg.Ctl, Dir: cfg.Dir}
	pendingRoot := os.Getenv("MOSDNS_PENDING_ROOT")
	if pendingRoot == "" {
		pendingRoot = os.Getenv("MOSDNS_SBIN_DIR")
	}
	if pendingRoot == "" {
		pendingRoot = "/usr/local/sbin"
	}
	var pending string
	if cfg.MaintenanceLock != "" {
		if !filepath.IsAbs(pendingRoot) {
			return fmt.Errorf("каталог снимков обслуживания должен быть абсолютным путём")
		}
		pending = filepath.Join(pendingRoot, ".mosdns-upgrade.pending")
	}
	service := &tools.Service{
		Dir:             cfg.Dir,
		MaintenanceLock: cfg.MaintenanceLock,
		PendingSnapshot: pending,
		API:             &mosdnsapi.Client{BaseURL: cfg.APIURL, ReadyFor: 10 * time.Second},
		Check:           command,
		Reloader:        command,
		ServiceStatus:   command.Status,
	}
	server := tools.NewServer(service)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	switch cfg.Transport {
	case "stdio":
		logger.Info("транспорт stdio: токен и ACL не применяются, граница — пользователь ОС")
		err = server.Run(ctx, &mcp.StdioTransport{})
		if errors.Is(err, context.Canceled) {
			return nil
		}
		return err
	case "http":
		return serveHTTP(ctx, logger, cfg, auth.Gate{ACL: acl, Token: token}, server)
	default:
		return fmt.Errorf("неизвестный транспорт %s", cfg.Transport)
	}
}

func serveHTTP(ctx context.Context, logger *slog.Logger, cfg config.Config, gate auth.Gate, server *mcp.Server) error {
	if !gate.Token.Enabled() {
		logger.Warn("bearer-токен не задан: на этом слушателе источник ограничивается только ACL")
	}
	handler := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server {
		return server
	}, &mcp.StreamableHTTPOptions{
		SessionTimeout:      30 * time.Minute,
		MaxRequestBodyBytes: 1 << 20,
		Logger:              logger,
	})
	mux := http.NewServeMux()
	mux.Handle("/mcp", gate.Wrap(handler))
	httpServer := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		IdleTimeout:       2 * time.Minute,
		ErrorLog:          slog.NewLogLogger(logger.Handler(), slog.LevelError),
	}

	if cfg.TLSCert != "" {
		if err := auth.CheckPrivateFileMode(cfg.TLSKey); err != nil {
			return err
		}
	}
	ln, err := listen(cfg)
	if err != nil {
		return err
	}
	defer ln.Close()
	if cfg.TLSCert != "" {
		pair, err := tls.LoadX509KeyPair(cfg.TLSCert, cfg.TLSKey)
		if err != nil {
			return fmt.Errorf("пара TLS: %w", err)
		}
		ln = tls.NewListener(ln, &tls.Config{
			Certificates: []tls.Certificate{pair},
			MinVersion:   tls.VersionTLS12,
		})
		logger.Info("слушатель TLS", "addr", cfg.Listen)
	} else if path, ok := cfg.UnixSocket(); ok {
		logger.Info("слушатель unix", "path", path)
	} else {
		logger.Info("слушатель HTTP без TLS", "addr", cfg.Listen)
	}

	errCh := make(chan error, 1)
	go func() {
		err := httpServer.Serve(ln)
		if errors.Is(err, http.ErrServerClosed) {
			err = nil
		}
		errCh <- err
	}()
	select {
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if err := httpServer.Shutdown(shutdownCtx); err != nil {
			logger.Error("остановка HTTP-сервера", "err", err)
		}
		return <-errCh
	case err := <-errCh:
		return err
	}
}

func listen(cfg config.Config) (net.Listener, error) {
	if path, ok := cfg.UnixSocket(); ok {
		if err := removeStaleSocket(path); err != nil {
			return nil, err
		}
		ln, err := net.Listen("unix", path)
		if err != nil {
			return nil, err
		}
		if err := os.Chmod(path, cfg.SocketMode); err != nil {
			_ = ln.Close()
			return nil, err
		}
		return ln, nil
	}
	return net.Listen("tcp", cfg.Listen)
}

func removeStaleSocket(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if info.Mode()&os.ModeSocket == 0 {
		return fmt.Errorf("%s существует и это не сокет", path)
	}
	conn, err := net.DialTimeout("unix", path, 200*time.Millisecond)
	if err == nil {
		_ = conn.Close()
		return fmt.Errorf("сокет %s уже используется другим процессом", path)
	}
	return os.Remove(path)
}

func fingerprint(args []string) error {
	if len(args) != 1 || args[0] == "" || strings.HasPrefix(args[0], "-") {
		return fmt.Errorf("использование: mosdns-mcp fingerprint <файл-сертификата.pem>")
	}
	sum, err := tlsutil.SHA256Fingerprint(args[0])
	if err != nil {
		return err
	}
	fmt.Printf("sha256 Fingerprint=%s\n", sum)
	return nil
}
