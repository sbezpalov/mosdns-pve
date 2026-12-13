package store

import "strings"

// Zone — суффикс из local-zones.txt.
type Zone struct {
	Name   string `json:"name"`
	Active bool   `json:"active"`
}

// ParseZones читает local-zones.txt. Строка «#lan: имя» — выключенная зона .lan.
func ParseZones(content string) []Zone {
	var out []Zone
	for _, line := range strings.Split(content, "\n") {
		trim := strings.TrimSpace(line)
		if trim == "" || (strings.HasPrefix(trim, "#") && !strings.HasPrefix(trim, "#lan:")) {
			continue
		}
		active := true
		if strings.HasPrefix(trim, "#lan:") {
			active = false
			trim = strings.TrimSpace(strings.TrimPrefix(trim, "#lan:"))
		}
		token, ok := ruleToken(trim)
		token = strings.TrimPrefix(token, "domain:")
		if !ok || token == "" || strings.Contains(token, ":") {
			continue
		}
		out = append(out, Zone{Name: strings.TrimSuffix(token, "."), Active: active})
	}
	return out
}

// ZoneFor подбирает самую длинную зону, которой принадлежит имя.
func ZoneFor(name string, zones []Zone) (Zone, bool) {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	var best Zone
	found := false
	for _, zone := range zones {
		z := strings.ToLower(zone.Name)
		if name == z || strings.HasSuffix(name, "."+z) {
			if !found || len(z) > len(best.Name) {
				best = zone
				found = true
			}
		}
	}
	return best, found
}

// SwitchLANMarkers повторяет set_lan_markers из vm/common.sh для local-zones.txt и hosts-home.txt.
func SwitchLANMarkers(content string, enable bool) string {
	lines := splitLines(content)
	for i, line := range lines {
		if enable {
			if strings.HasPrefix(line, "#lan: ") {
				lines[i] = strings.TrimPrefix(line, "#lan: ") + " #lan"
			}
		} else {
			if len(line) > 0 && !strings.HasPrefix(line, "#") && strings.HasSuffix(line, " #lan") {
				lines[i] = "#lan: " + strings.TrimSuffix(line, " #lan")
			}
		}
	}
	return joinLines(lines)
}
