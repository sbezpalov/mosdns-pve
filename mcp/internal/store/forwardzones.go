package store

import (
	"fmt"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// ForwardZonesFile — список суффиксов условной пересылки (группа ad).
const ForwardZonesFile = "ad-zones.txt"

// ListForwardZones возвращает непустые строки без комментариев.
func ListForwardZones(content string) []string {
	var out []string
	for _, line := range strings.Split(content, "\n") {
		token, ok := ruleToken(line)
		if ok {
			out = append(out, token)
		}
	}
	return out
}

// MutateForwardZone добавляет или удаляет суффикс зоны. Повторное добавление не дублирует строку.
func MutateForwardZone(content, action, zone string) (string, error) {
	if err := validate.OneOf("действие", action, "add", "delete"); err != nil {
		return "", err
	}
	checked, err := validate.Domain(zone)
	if err != nil {
		return "", err
	}
	lines := splitLines(content)
	found := -1
	for i, line := range lines {
		token, ok := ruleToken(line)
		if ok && strings.EqualFold(token, checked) {
			found = i
			break
		}
	}
	switch action {
	case "add":
		if found >= 0 {
			return joinLines(lines), nil
		}
		lines = append(lines, checked)
	case "delete":
		if found < 0 {
			return "", fmt.Errorf("зона %s в списке не найдена", checked)
		}
		lines = append(lines[:found], lines[found+1:]...)
	}
	return joinLines(lines), nil
}
