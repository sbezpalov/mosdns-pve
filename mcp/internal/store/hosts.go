package store

import (
	"fmt"
	"net"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// HostRecord — одна запись локальной зоны.
type HostRecord struct {
	Name     string   `json:"name"`
	IPs      []string `json:"ips"`
	IPv6s    []string `json:"ipv6s,omitempty"`
	Disabled bool     `json:"disabled"`
}

type hostLine struct {
	record   bool
	disabled bool
	name     string
	ips      []string
	ipv6s    []string
	comment  string
	raw      string
}

// ParseHosts читает hosts-home.txt. Комментарии и строки #lan сохраняются при правке отдельно.
func ParseHosts(content string) []HostRecord {
	records, _ := parseHosts(content, false)
	return records
}

// ParseProfileHosts запрещает пропускать записи при полной замене hosts-home.txt.
func ParseProfileHosts(content string) ([]HostRecord, error) {
	return parseHosts(content, true)
}

func parseHosts(content string, strict bool) ([]HostRecord, error) {
	var out []HostRecord
	for i, line := range splitLines(content) {
		parsed, ok := parseHostLine(line)
		if !ok {
			if strict {
				record := strings.TrimPrefix(strings.TrimSpace(line), "#lan:")
				if _, present := ruleToken(record); present {
					return nil, fmt.Errorf("hosts-home.txt:%d: запись не представима в HA-профиле версии 1", i+1)
				}
			}
			continue
		}
		out = append(out, HostRecord{
			Name:     parsed.name,
			IPs:      append([]string(nil), parsed.ips...),
			IPv6s:    append([]string(nil), parsed.ipv6s...),
			Disabled: parsed.disabled,
		})
	}
	return out, nil
}

// MutateHosts добавляет, заменяет или удаляет соответствие имя→IPv4/IPv6.
// disabled относится только к добавлению: такая строка пишется как «#lan:» и не попадает в PTR,
// пока зона не включена через mosdns-ctl lan on.
func MutateHosts(content, action, name, ip string, disabled bool) (string, error) {
	switch action {
	case "add", "update", "delete":
	default:
		return "", fmt.Errorf("действие hosts должно быть add, update или delete")
	}
	checkedName, err := validate.HostName(name)
	if err != nil {
		return "", err
	}
	checkedIP := ""
	isIPv6 := false
	if action != "delete" {
		checkedIP, isIPv6, err = validate.IPAddr(ip)
		if err != nil {
			return "", err
		}
	}

	lines := splitLines(content)
	var matches []int
	for i, line := range lines {
		parsed, ok := parseHostLine(line)
		if ok && strings.EqualFold(strings.TrimSuffix(parsed.name, "."), checkedName) {
			matches = append(matches, i)
		}
	}

	switch action {
	case "add":
		if len(matches) > 0 {
			return "", fmt.Errorf("имя %s уже есть; для замены адреса используйте update", checkedName)
		}
		comment := ""
		if !disabled && strings.HasSuffix(strings.ToLower(checkedName), ".lan") {
			comment = " #lan"
		}
		fresh := formatHostLine(checkedName, []string{checkedIP}, disabled, comment)
		lines = insertHost(lines, fresh)
	case "update":
		if len(matches) == 0 {
			return "", fmt.Errorf("имя %s не найдено", checkedName)
		}
		chosen := matches[0]
		for _, idx := range matches {
			if p, ok := parseHostLine(lines[idx]); ok && !p.disabled {
				chosen = idx
				break
			}
		}
		parsed, _ := parseHostLine(lines[chosen])
		var merged []string
		if isIPv6 {
			merged = append(merged, parsed.ips...)
			merged = append(merged, checkedIP)
		} else {
			merged = append(merged, checkedIP)
			merged = append(merged, parsed.ipv6s...)
		}
		lines[chosen] = formatHostLine(parsed.name, merged, parsed.disabled, parsed.comment)
		if len(matches) > 1 {
			drop := make([]int, 0, len(matches)-1)
			for _, idx := range matches {
				if idx != chosen {
					drop = append(drop, idx)
				}
			}
			lines = filterOutLines(lines, drop)
		}
	case "delete":
		if len(matches) == 0 {
			return "", fmt.Errorf("имя %s не найдено", checkedName)
		}
		lines = filterOutLines(lines, matches)
	}
	return joinLines(lines), nil
}

func insertHost(lines []string, fresh string) []string {
	for i, line := range lines {
		if strings.HasPrefix(strings.TrimSpace(line), "#lan:") {
			out := make([]string, 0, len(lines)+1)
			out = append(out, lines[:i]...)
			out = append(out, fresh)
			out = append(out, lines[i:]...)
			return out
		}
	}
	return append(lines, fresh)
}

func formatHostLine(name string, ips []string, disabled bool, comment string) string {
	var b strings.Builder
	if disabled {
		b.WriteString("#lan: ")
	}
	b.WriteString(name)
	b.WriteString("  ")
	b.WriteString(strings.Join(ips, " "))
	b.WriteString(comment)
	return b.String()
}

func parseHostLine(line string) (hostLine, bool) {
	trim := strings.TrimSpace(line)
	if trim == "" || (strings.HasPrefix(trim, "#") && !strings.HasPrefix(trim, "#lan:")) {
		return hostLine{}, false
	}
	disabled := false
	rest := trim
	if strings.HasPrefix(rest, "#lan:") {
		disabled = true
		rest = strings.TrimSpace(strings.TrimPrefix(rest, "#lan:"))
	}
	comment := ""
	if idx := strings.IndexByte(rest, '#'); idx >= 0 {
		data := strings.TrimRight(rest[:idx], " \t")
		comment = rest[len(data):]
		rest = data
	}
	fields := strings.Fields(rest)
	if len(fields) < 2 {
		return hostLine{}, false
	}
	name := strings.TrimPrefix(fields[0], "full:")
	if name == "" || strings.Contains(name, ":") {
		return hostLine{}, false
	}
	ips := make([]string, 0, len(fields)-1)
	var ipv6s []string
	for _, field := range fields[1:] {
		ip := net.ParseIP(field)
		if ip == nil {
			return hostLine{}, false
		}
		if v4 := ip.To4(); v4 != nil {
			ips = append(ips, v4.String())
		} else {
			ipv6s = append(ipv6s, ip.String())
		}
	}
	if len(ips) == 0 && len(ipv6s) == 0 {
		return hostLine{}, false
	}
	return hostLine{record: true, disabled: disabled, name: name, ips: ips, ipv6s: ipv6s, comment: comment, raw: line}, true
}

func splitLines(content string) []string {
	content = strings.ReplaceAll(content, "\r\n", "\n")
	content = strings.TrimRight(content, "\n")
	if content == "" {
		return nil
	}
	return strings.Split(content, "\n")
}

func joinLines(lines []string) string {
	if len(lines) == 0 {
		return ""
	}
	return strings.Join(lines, "\n") + "\n"
}
