package store

import (
	"fmt"
	"net"
	"strings"
)

// GeneratePTR повторяет mosdns-ctl gen-ptr: IPv4 из hosts-home.txt становятся
// записями in-addr.arpa. Строки с «#» пропускаются, первое имя для адреса побеждает.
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
			if ip == nil || ip.To4() == nil {
				continue
			}
			v4 := ip.To4()
			text := v4.String()
			if _, ok := seen[text]; ok {
				continue
			}
			seen[text] = struct{}{}
			fmt.Fprintf(&b, "%d.%d.%d.%d.in-addr.arpa. 300 IN PTR %s.\n", v4[3], v4[2], v4[1], v4[0], name)
		}
	}
	if b.Len() == 0 {
		return "invalid.in-addr.arpa. 300 IN PTR invalid.\n"
	}
	return b.String()
}
