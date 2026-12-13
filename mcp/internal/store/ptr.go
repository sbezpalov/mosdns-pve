package store

import (
	"fmt"
	"net"
	"strings"
)

// GeneratePTR собирает PTR-записи (in-addr.arpa и ip6.arpa) из hosts-home.txt.
// Строки с «#» пропускаются, первое имя для адреса побеждает.
// Пустой результат заменяется служебной записью, потому что плагин arbitrary
// не принимает пустой файл.
func GeneratePTR(hosts string) string {
	seen := map[string]struct{}{}
	var b strings.Builder
	for _, line := range strings.Split(hosts, "\n") {
		trim := strings.TrimSpace(line)
		if trim == "" || strings.HasPrefix(trim, "#") {
			continue
		}
		fields := strings.Fields(trim)
		if len(fields) < 2 {
			continue
		}
		name := fields[0]
		switch {
		case strings.HasPrefix(name, "full:"):
			name = strings.TrimPrefix(name, "full:")
		case strings.HasPrefix(name, "domain:"), strings.HasPrefix(name, "keyword:"), strings.HasPrefix(name, "regexp:"):
			continue
		}
		name = strings.TrimSuffix(name, ".")
		for _, field := range fields[1:] {
			if strings.HasPrefix(field, "#") {
				break
			}
			ip := net.ParseIP(field)
			if ip == nil {
				continue
			}
			if v4 := ip.To4(); v4 != nil {
				text := v4.String()
				if _, ok := seen[text]; ok {
					continue
				}
				seen[text] = struct{}{}
				fmt.Fprintf(&b, "%d.%d.%d.%d.in-addr.arpa. 300 IN PTR %s.\n", v4[3], v4[2], v4[1], v4[0], name)
				continue
			}
			v6 := ip.To16()
			if v6 == nil {
				continue
			}
			text := ip.String()
			if _, ok := seen[text]; ok {
				continue
			}
			seen[text] = struct{}{}
			fmt.Fprintf(&b, "%s.ip6.arpa. 300 IN PTR %s.\n", reverseIPv6Nibbles(v6), name)
		}
	}
	if b.Len() == 0 {
		return "invalid.in-addr.arpa. 300 IN PTR invalid.\n"
	}
	return b.String()
}

func reverseIPv6Nibbles(ip net.IP) string {
	parts := make([]string, 0, 32)
	for i := len(ip) - 1; i >= 0; i-- {
		b := ip[i]
		parts = append(parts, fmt.Sprintf("%x", b&0x0f), fmt.Sprintf("%x", b>>4))
	}
	return strings.Join(parts, ".")
}

// GenerateLocalNames собирает domain_set активных локальных имён для различения NODATA и NXDOMAIN.
func GenerateLocalNames(hostsNode, hostsHome, localRecords string) string {
	seen := map[string]struct{}{}
	var out []string
	addToken := func(token string) {
		switch {
		case strings.HasPrefix(token, "domain:"), strings.HasPrefix(token, "keyword:"), strings.HasPrefix(token, "regexp:"):
			if _, ok := seen[token]; !ok {
				seen[token] = struct{}{}
				out = append(out, token)
			}
			return
		}
		clean := strings.TrimSuffix(strings.ToLower(strings.TrimPrefix(token, "full:")), ".")
		if clean == "" || strings.HasSuffix(clean, ".invalid") {
			return
		}
		rule := "full:" + clean
		if _, ok := seen[rule]; !ok {
			seen[rule] = struct{}{}
			out = append(out, rule)
		}
	}
	for _, src := range []string{hostsNode, hostsHome} {
		for _, raw := range strings.Split(src, "\n") {
			if idx := strings.IndexByte(raw, '#'); idx >= 0 {
				raw = raw[:idx]
			}
			fields := strings.Fields(raw)
			if len(fields) >= 2 {
				addToken(fields[0])
			}
		}
	}
	for _, raw := range strings.Split(localRecords, "\n") {
		fields := strings.Fields(raw)
		// Owner, type and data suffice. TTL and class are optional.
		if len(fields) < 3 || strings.IndexByte(";$#", fields[0][0]) >= 0 {
			continue
		}
		addToken(fields[0])
	}
	if len(out) == 0 {
		return "# empty\n"
	}
	return strings.Join(out, "\n") + "\n"
}
