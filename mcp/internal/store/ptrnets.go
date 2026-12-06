package store

import (
	"fmt"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// ListPTRNets возвращает CIDR из ptr-nets.txt.
func ListPTRNets(content string) []string {
	var out []string
	for _, line := range strings.Split(content, "\n") {
		trim := strings.TrimSpace(line)
		if trim == "" || strings.HasPrefix(trim, "#") {
			continue
		}
		fields := strings.Fields(trim)
		if len(fields) > 0 {
			out = append(out, fields[0])
		}
	}
	return out
}

// MutatePTRNet добавляет или удаляет сеть, для которой mosdns отвечает на PTR.
func MutatePTRNet(content, action, cidr string) (string, error) {
	if err := validate.OneOf("действие", action, "add", "delete"); err != nil {
		return "", err
	}
	checked, err := validate.CIDRv4(cidr)
	if err != nil {
		return "", err
	}
	lines := splitLines(content)
	found := -1
	for i, line := range lines {
		trim := strings.TrimSpace(line)
		if trim == "" || strings.HasPrefix(trim, "#") {
			continue
		}
		if strings.EqualFold(strings.Fields(trim)[0], checked) {
			found = i
			break
		}
	}
	switch action {
	case "add":
		if found >= 0 {
			return "", fmt.Errorf("сеть %s уже есть в ptr-nets.txt", checked)
		}
		lines = append(lines, checked)
	case "delete":
		if found < 0 {
			return "", fmt.Errorf("сеть %s не найдена в ptr-nets.txt", checked)
		}
		if len(ListPTRNets(joinLines(removeLine(lines, found)))) == 0 {
			return "", fmt.Errorf("нельзя удалить последнюю сеть PTR")
		}
		lines = removeLine(lines, found)
	}
	return joinLines(lines), nil
}

func removeLine(lines []string, index int) []string {
	return append(append([]string{}, lines[:index]...), lines[index+1:]...)
}
