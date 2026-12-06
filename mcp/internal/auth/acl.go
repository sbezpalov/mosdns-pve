// Package auth ограничивает HTTP-транспорт MCP: список источников и bearer-токен.
package auth

import (
	"fmt"
	"net"
	"strings"
)

// DefaultACL — только петлевой интерфейс. Удалённый OpenClaw добавляется явно.
const DefaultACL = "127.0.0.1/32,::1/128"

// ACL — набор сетей, с которых принимается HTTP-запрос.
type ACL struct {
	nets []*net.IPNet
}

// ParseACL разбирает список CIDR через запятую.
// Сети 0.0.0.0/0 и ::/0 отклоняются: это уже не список источников.
func ParseACL(raw string) (ACL, error) {
	if strings.TrimSpace(raw) == "" {
		raw = DefaultACL
	}
	var out ACL
	for _, part := range strings.Split(raw, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		_, network, err := net.ParseCIDR(part)
		if err != nil {
			ip := net.ParseIP(part)
			if ip == nil {
				return ACL{}, fmt.Errorf("некорректная сеть ACL %q", part)
			}
			if v4 := ip.To4(); v4 != nil {
				network = &net.IPNet{IP: v4, Mask: net.CIDRMask(32, 32)}
			} else {
				network = &net.IPNet{IP: ip, Mask: net.CIDRMask(128, 128)}
			}
		}
		ones, bits := network.Mask.Size()
		if ones == 0 && (bits == 32 || bits == 128) {
			return ACL{}, fmt.Errorf("сеть %s открывает MCP всем адресам", network)
		}
		if v4 := network.IP.To4(); v4 != nil && ones == 96 && bits == 128 {
			return ACL{}, fmt.Errorf("сеть %s открывает MCP всем адресам IPv4", network)
		}
		out.nets = append(out.nets, network)
	}
	if len(out.nets) == 0 {
		return ACL{}, fmt.Errorf("ACL пустой")
	}
	return out, nil
}

// Allow сообщает, входит ли адрес в ACL.
// IPv4-mapped IPv6 приводится к IPv4, чтобы 127.0.0.1/32 покрывал ::ffff:127.0.0.1.
func (a ACL) Allow(ip net.IP) bool {
	if ip == nil || len(a.nets) == 0 {
		return false
	}
	if v4 := ip.To4(); v4 != nil {
		ip = v4
	}
	for _, network := range a.nets {
		if network.Contains(ip) {
			return true
		}
	}
	return false
}

// IPFromRemoteAddr достаёт IP из http.Request.RemoteAddr.
// Пустой адрес и «@» — соединение unix-сокета, у него нет IP.
func IPFromRemoteAddr(remote string) (net.IP, bool) {
	if remote == "" || remote == "@" {
		return nil, false
	}
	host := remote
	if h, _, err := net.SplitHostPort(remote); err == nil {
		host = h
	}
	if i := strings.IndexByte(host, '%'); i >= 0 {
		host = host[:i]
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return nil, false
	}
	return ip, true
}
