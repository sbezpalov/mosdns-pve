package runtime

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

const maxCmdOutputBytes = 256 * 1024

// Command вызывает mosdns-ctl без оболочки.
type Command struct {
	Path string
	Dir  string
}

// Check запускает `mosdns-ctl check` в каталоге конфигурации.
func (c Command) Check(ctx context.Context, dir string) error {
	action := "check"
	if _, ok := ctx.Value(pendingKey{}).(*Pending); ok {
		action = "mcp-check"
	}
	_, err := c.output(ctx, dir, 30*time.Second, action)
	return err
}

// Reload запускает `mosdns-ctl reload`: проверка, сборка PTR, перезапуск OpenRC.
func (c Command) Reload(ctx context.Context) error {
	action := "reload"
	if _, ok := ctx.Value(pendingKey{}).(*Pending); ok {
		action = "mcp-reload"
	}
	_, err := c.output(ctx, c.Dir, 60*time.Second, action)
	return err
}

// CheckRecovery проверяет версию протокола до первой записи файлов.
func (c Command) CheckRecovery(ctx context.Context) error {
	out, err := c.output(ctx, c.Dir, 15*time.Second, "mcp-recovery-check")
	if err != nil {
		return fmt.Errorf("обновите комплект mosdns-pve для восстановления записей MCP: %w", err)
	}
	if strings.TrimSpace(out) != "2" {
		return fmt.Errorf("обновите комплект mosdns-pve для восстановления записей MCP: неизвестная версия протокола %q", strings.TrimSpace(out))
	}
	return nil
}

// Status возвращает текст `mosdns-ctl status`.
func (c Command) Status(ctx context.Context) (string, error) {
	return c.output(ctx, c.Dir, 15*time.Second, "status")
}

// Recover вызывает `mosdns-ctl recover` для завершения прерванного отката.
func (c Command) Recover(ctx context.Context) (string, error) {
	return c.output(ctx, c.Dir, 60*time.Second, "recover")
}

// UpdateLists запускает скрипт обновления списков без удержания MAINTENANCE_LOCK в MCP.
func (c Command) UpdateLists(ctx context.Context, scriptPath string, force, noRestart bool) (string, error) {
	var args []string
	if force {
		args = append(args, "--force")
	}
	if noRestart {
		args = append(args, "--no-restart")
	}
	cmd := Command{Path: scriptPath, Dir: c.Dir}
	return cmd.output(ctx, c.Dir, 5*time.Minute, args...)
}

func sanitizedEnv(dir string) []string {
	src := os.Environ()
	out := make([]string, 0, len(src)+1)
	for _, entry := range src {
		if strings.HasPrefix(entry, "MOSDNS_MCP_") {
			continue
		}
		if dir != "" && strings.HasPrefix(entry, "MOSDNS_DIR=") {
			continue
		}
		out = append(out, entry)
	}
	if dir != "" {
		out = append(out, "MOSDNS_DIR="+dir)
	}
	return out
}

type limitedBuffer struct {
	buf       bytes.Buffer
	truncated bool
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	avail := maxCmdOutputBytes - b.buf.Len()
	if avail > 0 {
		if len(p) > avail {
			_, _ = b.buf.Write(p[:avail])
			b.truncated = true
		} else {
			_, _ = b.buf.Write(p)
		}
	} else if len(p) > 0 {
		b.truncated = true
	}
	return len(p), nil
}

func (b *limitedBuffer) String() string {
	s := b.buf.String()
	if b.truncated {
		s += "\n...[вывод усечён]"
	}
	return s
}

func (c Command) output(ctx context.Context, dir string, timeout time.Duration, args ...string) (string, error) {
	if c.Path == "" {
		return "", fmt.Errorf("путь к mosdns-ctl не задан")
	}
	if _, err := os.Stat(c.Path); err != nil {
		return "", fmt.Errorf("mosdns-ctl %s недоступен: %w", c.Path, err)
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, c.Path, args...)
	configureCommand(cmd)
	if dir != "" {
		cmd.Dir = dir
	}
	cmd.Env = sanitizedEnv(dir)
	if lock, ok := ctx.Value(ctlLockKey{}).(string); ok {
		cmd.Env = append(cmd.Env, "MAINTENANCE_LOCK="+lock)
	}
	if pending, ok := ctx.Value(pendingKey{}).(*Pending); ok {
		// Первый переданный дескриптор доступен mosdns-ctl как fd 3.
		cmd.ExtraFiles = []*os.File{pending.lock}
	}
	var buf limitedBuffer
	cmd.Stdout = &buf
	cmd.Stderr = &buf
	if err := cmd.Run(); err != nil {
		return buf.String(), fmt.Errorf("mosdns-ctl %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(buf.String()))
	}
	return buf.String(), nil
}
