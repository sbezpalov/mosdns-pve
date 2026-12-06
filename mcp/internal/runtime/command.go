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
	_, err := c.output(ctx, dir, 30*time.Second, "check")
	return err
}

// Reload запускает `mosdns-ctl reload`: проверка, сборка PTR, перезапуск OpenRC.
func (c Command) Reload(ctx context.Context) error {
	_, err := c.output(ctx, c.Dir, 60*time.Second, "reload")
	return err
}

// Status возвращает текст `mosdns-ctl status`.
func (c Command) Status(ctx context.Context) (string, error) {
	return c.output(ctx, c.Dir, 15*time.Second, "status")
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
	var buf limitedBuffer
	cmd.Stdout = &buf
	cmd.Stderr = &buf
	if err := cmd.Run(); err != nil {
		return buf.String(), fmt.Errorf("mosdns-ctl %s: %w: %s", strings.Join(args, " "), err, strings.TrimSpace(buf.String()))
	}
	return buf.String(), nil
}
