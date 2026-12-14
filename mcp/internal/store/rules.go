package store

import (
	"bufio"
	"fmt"
	"os"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/fileutil"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// Списки, которые обновлятор подменяет целиком (lists/*.txt), этим пакетом не правятся.
const (
	RuleAllow      = "allow"
	RuleExtraAllow = "extra_allow"
	RuleForceBlock = "force_block"
	RuleExtraBlock = "extra_block"
	RuleExtraRU    = "extra_ru"
)

// RulePath возвращает путь относительно каталога mosdns.
func RulePath(kind string) (string, error) {
	switch kind {
	case RuleAllow:
		return "allow-domains.txt", nil
	case RuleExtraAllow:
		return "extra-allow.txt", nil
	case RuleForceBlock:
		return "force-block.txt", nil
	case RuleExtraBlock:
		return "extra-block.txt", nil
	case RuleExtraRU:
		return "extra-ru.txt", nil
	default:
		return "", fmt.Errorf("список %q не редактируется; допустимы allow, extra_allow, force_block, extra_block, extra_ru", kind)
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

// RuleFileStats связывает счётчики с той же версией файла, из которой они прочитаны.
type RuleFileStats struct {
	Info  os.FileInfo
	Lines int
	Rules int
}

// InspectRulesFile подсчитывает строки и правила за один проход.
func InspectRulesFile(path string) (RuleFileStats, error) {
	f, info, err := fileutil.OpenRegular(path)
	if err != nil {
		return RuleFileStats{}, err
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 16*1024), 1024*1024)
	stats := RuleFileStats{Info: info}
	for scanner.Scan() {
		stats.Lines++
		if _, ok := ruleToken(scanner.Text()); ok {
			stats.Rules++
		}
	}
	if err := scanner.Err(); err != nil {
		return RuleFileStats{}, err
	}
	return stats, nil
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
	matches := findRuleMatches(lines, checked)
	switch action {
	case "add":
		if len(matches) > 0 {
			return joinLines(lines), nil
		}
		lines = append(lines, checked)
	case "remove":
		if len(matches) == 0 {
			return "", fmt.Errorf("домен %s в списке не найден", checked)
		}
		lines = filterOutLines(lines, matches)
	}
	return joinLines(lines), nil
}

func findRuleMatches(lines []string, target string) []int {
	var matches []int
	for i, line := range lines {
		token, ok := ruleToken(line)
		if ok && strings.EqualFold(token, target) {
			matches = append(matches, i)
		}
	}
	return matches
}

func filterOutLines(lines []string, indices []int) []string {
	drop := make(map[int]struct{}, len(indices))
	for _, idx := range indices {
		drop[idx] = struct{}{}
	}
	out := make([]string, 0, len(lines))
	for i, line := range lines {
		if _, skip := drop[i]; !skip {
			out = append(out, line)
		}
	}
	return out
}

func ruleToken(line string) (string, bool) {
	data, _, _ := strings.Cut(line, "#")
	fields := strings.Fields(data)
	if len(fields) == 0 {
		return "", false
	}
	return fields[0], true
}
