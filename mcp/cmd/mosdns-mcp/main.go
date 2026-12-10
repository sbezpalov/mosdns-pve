// Command mosdns-mcp — MCP-сервер для mosdns на гостевой Alpine.
package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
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
	case len(os.Args) == 2 && (os.Args[1] == "version" || os.Args[1] == "--version"):
		fmt.Printf("mosdns-mcp %s\n", tools.Version)
		return nil
	case len(os.Args) == 2 && os.Args[1] == "fingerprint":
		return fmt.Errorf("использование: mosdns-mcp fingerprint <файл-сертификата.pem>")
	case len(os.Args) >= 2 && os.Args[1] == "fingerprint":
		return fingerprint(os.Args[2:])
	case len(os.Args) == 1 || (len(os.Args) == 2 && os.Args[1] == "serve"):
	default:
		return fmt.Errorf("использование: mosdns-mcp [serve] | mosdns-mcp fingerprint <файл-сертификата.pem> | mosdns-mcp version")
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
		Recoverer:       command.Recover,
		ListsUpdater: func(ctx context.Context, force, noRestart bool) (string, error) {
			return command.UpdateLists(ctx, cfg.UpdateListsPath, force, noRestart)
		},
		ServiceStatus: command.Status,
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

	var tlsPair *tls.Certificate
	if cfg.TLSCert != "" {
		pair, err := loadTLSKeyPair(cfg.TLSCert, cfg.TLSKey)
		if err != nil {
			return err
		}
		tlsPair = &pair
	}
	ln, err := listen(cfg)
	if err != nil {
		return err
	}
	defer ln.Close()
	if tlsPair != nil {
		ln = tls.NewListener(ln, &tls.Config{
			Certificates: []tls.Certificate{*tlsPair},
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

const maxTLSKeyBytes = 1 << 20

func loadTLSKeyPair(certPath, keyPath string) (tls.Certificate, error) {
	f, err := os.Open(keyPath)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("ключ TLS %s: %w", keyPath, err)
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("ключ TLS %s: %w", keyPath, err)
	}
	if err := auth.CheckPrivateFileInfo(info, keyPath); err != nil {
		return tls.Certificate{}, err
	}
	keyPEM, err := io.ReadAll(io.LimitReader(f, maxTLSKeyBytes+1))
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("ключ TLS %s: %w", keyPath, err)
	}
	if len(keyPEM) > maxTLSKeyBytes {
		return tls.Certificate{}, fmt.Errorf("ключ TLS %s превышает %d байт", keyPath, maxTLSKeyBytes)
	}
	cf, err := os.Open(certPath)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("сертификат TLS %s: %w", certPath, err)
	}
	defer cf.Close()
	cinfo, err := cf.Stat()
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("сертификат TLS %s: %w", certPath, err)
	}
	if !cinfo.Mode().IsRegular() {
		return tls.Certificate{}, fmt.Errorf("сертификат TLS %s должен быть обычным файлом", certPath)
	}
	certPEM, err := io.ReadAll(io.LimitReader(cf, maxTLSKeyBytes+1))
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("сертификат TLS %s: %w", certPath, err)
	}
	if len(certPEM) > maxTLSKeyBytes {
		return tls.Certificate{}, fmt.Errorf("сертификат TLS %s превышает %d байт", certPath, maxTLSKeyBytes)
	}
	pair, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("пара TLS: %w", err)
	}
	return pair, nil
}

func listen(cfg config.Config) (net.Listener, error) {
	if path, ok := cfg.UnixSocket(); ok {
		return listenUnix(path, cfg.SocketMode)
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
