package store

import (
	"fmt"
	"strings"
)

// Zone — суффикс из local-zones.txt.
type Zone struct {
	Name   string `json:"name"`
	Active bool   `json:"active"`
}

// ParseZones читает local-zones.txt. Строка «#lan: имя» — выключенная зона .lan.
func ParseZones(content string) []Zone {
	zones, _ := parseZones(content, false)
	return zones
}

// ParseProfileZones не позволяет потерять правила, которые не являются суффиксами.
func ParseProfileZones(content string) ([]Zone, error) {
	return parseZones(content, true)
}

func parseZones(content string, strict bool) ([]Zone, error) {
	var out []Zone
	for i, line := range strings.Split(content, "\n") {
		trim := strings.TrimSpace(line)
		if trim == "" || (strings.HasPrefix(trim, "#") && !strings.HasPrefix(trim, "#lan:")) {
			continue
		}
		active := true
		if strings.HasPrefix(trim, "#lan:") {
			active = false
			trim = strings.TrimSpace(strings.TrimPrefix(trim, "#lan:"))
		}
		if strict {
			data, _, _ := strings.Cut(trim, "#")
			if len(strings.Fields(data)) > 1 {
				return nil, fmt.Errorf("local-zones.txt:%d: укажите одну зону на строку", i+1)
			}
		}
		token, ok := ruleToken(trim)
		if !ok {
			continue
		}
		name := strings.TrimSuffix(strings.TrimPrefix(token, "domain:"), ".")
		if name == "" || strings.Contains(name, ":") {
			if strict {
				return nil, fmt.Errorf("local-zones.txt:%d: HA-профиль версии 1 поддерживает только суффиксы зон", i+1)
			}
			continue
		}
		out = append(out, Zone{Name: name, Active: active})
	}
	return out, nil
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
