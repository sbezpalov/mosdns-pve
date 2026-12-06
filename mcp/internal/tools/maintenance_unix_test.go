//go:build unix

package tools

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/runtime"
)

func TestMutationSharesMaintenanceLock(t *testing.T) {
	dir := t.TempDir()
	ruleFile := filepath.Join(dir, "extra-block.txt")
	const original = "domain:existing.example\n"
	if err := os.WriteFile(ruleFile, []byte(original), 0o644); err != nil {
		t.Fatal(err)
	}
	global := filepath.Join(dir, "maintenance.flock")
	file, err := os.OpenFile(global, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MAINTENANCE_LOCK", global)
	probe := filepath.Join(dir, "probe.sh")
	if err := os.WriteFile(probe, []byte(`#!/bin/sh
set -eu
[ "$MAINTENANCE_LOCK" = "$MOSDNS_DIR/.mcp-backup/mosdns-ctl.lock" ]
if command -v flock >/dev/null 2>&1; then
  flock -n "$MAINTENANCE_LOCK" true
fi
`), 0o700); err != nil {
		t.Fatal(err)
	}
	command := runtime.Command{Path: probe, Dir: dir}
	service := &Service{
		Dir:             dir,
		MaintenanceLock: global,
		Check: checkFunc(func(ctx context.Context, dir string) error {
			if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); !errors.Is(err, syscall.EWOULDBLOCK) {
				return fmt.Errorf("общая блокировка не удерживается во время проверки: %v", err)
			}
			return command.Check(ctx, dir)
		}),
	}
	apply := func() error {
		_, err := service.SetRule(context.Background(), "extra_block", "add", "blocked.example", false, true, false)
		return err
	}
	if err := apply(); !errors.Is(err, syscall.EWOULDBLOCK) {
		t.Fatalf("изменение при занятой блокировке: %v", err)
	}
	if body, err := os.ReadFile(ruleFile); err != nil || string(body) != original {
		t.Fatalf("конфигурация изменилась до захвата блокировки: %q, %v", body, err)
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	if err := apply(); err != nil {
		t.Fatal(err)
	}
	if body, err := os.ReadFile(ruleFile); err != nil || string(body) != original+"blocked.example\n" {
		t.Fatalf("правило не сохранено после захвата блокировки: %q, %v", body, err)
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatalf("блокировка не освобождена после изменения: %v", err)
	}
}
