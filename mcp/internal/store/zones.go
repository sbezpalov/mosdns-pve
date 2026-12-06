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
		fields := strings.Fields(trim)
		if len(fields) == 0 || strings.Contains(fields[0], ":") {
			continue
		}
		out = append(out, Zone{Name: strings.TrimSuffix(fields[0], "."), Active: active})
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
