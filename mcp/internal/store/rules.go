package store

import (
	"bufio"
	"fmt"
	"os"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// Списки, которые обновлятор подменяет целиком (lists/*.txt), этим пакетом не правятся.
const (
	RuleAllow      = "allow"
	RuleForceBlock = "force_block"
	RuleExtraBlock = "extra_block"
	RuleExtraRU    = "extra_ru"
)

// RulePath возвращает путь относительно каталога mosdns.
func RulePath(kind string) (string, error) {
	switch kind {
	case RuleAllow:
		return "allow-domains.txt", nil
	case RuleForceBlock:
		return "force-block.txt", nil
	case RuleExtraBlock:
		return "extra-block.txt", nil
	case RuleExtraRU:
		return "extra-ru.txt", nil
	default:
		return "", fmt.Errorf("список %q не редактируется; допустимы allow, force_block, extra_block, extra_ru", kind)
	}
}

// ListRules возвращает непустые строки без комментариев.
func ListRules(content string) []string {
	var out []string
	for _, line := range strings.Split(content, "\n") {
		token, ok := ruleToken(line)
		if ok {
			out = append(out, token)
		}
	}
	return out
}

// CountRulesFile подсчитывает правила в файле потоково (без загрузки всего списка в память).
func CountRulesFile(path string) (int, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 16*1024), 1024*1024)
	count := 0
	for scanner.Scan() {
		if _, ok := ruleToken(scanner.Text()); ok {
			count++
		}
	}
	if err := scanner.Err(); err != nil {
		return 0, err
	}
	return count, nil
}

// MutateRule добавляет или удаляет домен. Повторное добавление не дублирует строку.
func MutateRule(content, action, domain string) (string, error) {
	if err := validate.OneOf("действие", action, "add", "remove"); err != nil {
		return "", err
	}
	checked, err := validate.Domain(domain)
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
	case "remove":
		if found < 0 {
			return "", fmt.Errorf("домен %s в списке не найден", checked)
		}
		lines = append(lines[:found], lines[found+1:]...)
	}
	return joinLines(lines), nil
}

func ruleToken(line string) (string, bool) {
	trim := strings.TrimSpace(line)
	if trim == "" || strings.HasPrefix(trim, "#") {
		return "", false
	}
	fields := strings.Fields(trim)
	if len(fields) == 0 {
		return "", false
	}
	return fields[0], true
}
