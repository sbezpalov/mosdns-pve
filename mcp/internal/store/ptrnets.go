package store

import (
	"fmt"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// ListPTRNets возвращает CIDR из ptr-nets.txt.
func ListPTRNets(content string) []string {
	return ListRules(content)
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
	var matches []int
	for i, line := range lines {
		tok, ok := ruleToken(line)
		if !ok {
			continue
		}
		if canon, err := validate.CIDRv4(tok); err == nil {
			tok = canon
		}
		if strings.EqualFold(tok, checked) {
			matches = append(matches, i)
		}
	}
	switch action {
	case "add":
		if len(matches) > 0 {
			return "", fmt.Errorf("сеть %s уже есть в ptr-nets.txt", checked)
		}
		lines = append(lines, checked)
	case "delete":
		if len(matches) == 0 {
			return "", fmt.Errorf("сеть %s не найдена в ptr-nets.txt", checked)
		}
		remaining := filterOutLines(lines, matches)
		validRemaining := 0
		for _, tok := range ListPTRNets(joinLines(remaining)) {
			if _, err := validate.CIDRv4(tok); err == nil {
				validRemaining++
			}
		}
		if validRemaining == 0 {
			return "", fmt.Errorf("нельзя удалить последнюю сеть PTR")
		}
		lines = remaining
	}
	return joinLines(lines), nil
}
