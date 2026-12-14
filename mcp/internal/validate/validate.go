// Package validate проверяет аргументы инструментов MCP до записи файлов.
package validate

import (
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

const (
	maxDomainLen = 253
	apiPortNum   = 9099
)

// domainRE допускает голое имя и префиксы mosdns full:/domain:/keyword:.
// regexp: намеренно не принимается: такое правило легко сделать слишком широким.
var domainRE = regexp.MustCompile(`^(?:(full|domain|keyword):)?([a-zA-Z0-9_](?:[a-zA-Z0-9_-]{0,61}[a-zA-Z0-9_])?(?:\.[a-zA-Z0-9_](?:[a-zA-Z0-9_-]{0,61}[a-zA-Z0-9_])?)*)$`)

var tagRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$`)

// Domain проверяет домен из списков маршрутизации и блокировки.
func Domain(raw string) (string, error) {
	name := strings.TrimSpace(raw)
	if name == "" {
		return "", fmt.Errorf("домен пустой")
	}
	if strings.ContainsAny(name, " \t#/\\") || strings.Contains(name, "..") {
		return "", fmt.Errorf("недопустимый домен %q", raw)
	}
	domain := name
	if _, suffix, ok := strings.Cut(name, ":"); ok {
		domain = suffix
	}
	if len(domain) > maxDomainLen {
		return "", fmt.Errorf("домен длиннее %d символов", maxDomainLen)
	}
	if !domainRE.MatchString(name) {
		return "", fmt.Errorf("недопустимый домен %q", raw)
	}
	return name, nil
}

// HostName проверяет имя локальной зоны без префикса mosdns.
func HostName(raw string) (string, error) {
	name := strings.TrimSpace(raw)
	name = strings.TrimSuffix(name, ".")
	if strings.Contains(name, ":") {
		return "", fmt.Errorf("имя хоста не должно содержать префикс mosdns")
	}
	checked, err := Domain(name)
	if err != nil {
		return "", err
	}
	if !strings.Contains(checked, ".") {
		return "", fmt.Errorf("имя хоста должно быть полным, например wb.home.arpa")
	}
	return checked, nil
}

// IPv4 проверяет адрес для записи hosts и PTR.
func IPv4(raw string) (string, error) {
	ip := net.ParseIP(strings.TrimSpace(raw))
	if ip == nil || ip.To4() == nil {
		return "", fmt.Errorf("нужен адрес IPv4, получено %q", raw)
	}
	v4 := ip.To4()
	if v4.Equal(net.IPv4zero) || v4.Equal(net.IPv4bcast) {
		return "", fmt.Errorf("адрес %s для записи hosts не подходит", v4)
	}
	return v4.String(), nil
}

// IPAddr проверяет IPv4 или IPv6 адрес для записи hosts и PTR.
func IPAddr(raw string) (string, bool, error) {
	trimmed := strings.TrimSpace(raw)
	if strings.Contains(trimmed, "%") {
		return "", false, fmt.Errorf("адрес %q не должен содержать зону интерфейса", raw)
	}
	ip := net.ParseIP(trimmed)
	if ip == nil {
		return "", false, fmt.Errorf("нужен адрес IPv4 или IPv6, получено %q", raw)
	}
	if v4 := ip.To4(); v4 != nil {
		if v4.Equal(net.IPv4zero) || v4.Equal(net.IPv4bcast) {
			return "", false, fmt.Errorf("адрес %s для записи hosts не подходит", v4)
		}
		return v4.String(), false, nil
	}
	if ip.Equal(net.IPv6unspecified) {
		return "", false, fmt.Errorf("адрес %s для записи hosts не подходит", ip)
	}
	return ip.String(), true, nil
}

// CIDRv4 проверяет сеть для ptr-nets.txt.
func CIDRv4(raw string) (string, error) {
	_, network, err := net.ParseCIDR(strings.TrimSpace(raw))
	if err != nil || network.IP.To4() == nil {
		return "", fmt.Errorf("нужна сеть IPv4 в виде CIDR, получено %q", raw)
	}
	ones, bits := network.Mask.Size()
	if bits != 32 || ones == 0 {
		return "", fmt.Errorf("сеть %s слишком широкая", network)
	}
	return network.String(), nil
}

// Tag проверяет тег upstream в forward-*.yaml.
func Tag(raw string) (string, error) {
	tag := strings.TrimSpace(raw)
	if !tagRE.MatchString(tag) {
		return "", fmt.Errorf("недопустимый тег %q", raw)
	}
	return tag, nil
}

// DialAddr — необязательный IP, на который mosdns открывает соединение.
func DialAddr(raw string) (string, error) {
	if strings.TrimSpace(raw) == "" {
		return "", nil
	}
	ip := net.ParseIP(strings.TrimSpace(raw))
	if ip == nil {
		return "", fmt.Errorf("dial_addr должен быть IP")
	}
	if v4 := ip.To4(); v4 != nil {
		return v4.String(), nil
	}
	return ip.String(), nil
}

// UpstreamAddr проверяет адрес upstream для группы local, doh, dot или ad.
func UpstreamAddr(group, raw string) (string, error) {
	if strings.ContainsAny(raw, "\r\n") {
		return "", fmt.Errorf("адрес upstream содержит перевод строки")
	}
	addr := strings.TrimSpace(raw)
	if addr == "" {
		return "", fmt.Errorf("адрес upstream пустой")
	}
	switch group {
	case "local", "ad", "router":
		return localUpstream(addr)
	case "doh":
		u, err := url.Parse(addr)
		if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil {
			return "", fmt.Errorf("для DoH нужен адрес https://хост/путь")
		}
		if strings.ContainsAny(addr, "\r\n\t ") || strings.HasSuffix(u.Host, ":") {
			return "", fmt.Errorf("недопустимый адрес DoH")
		}
		host := u.Hostname()
		if strings.HasPrefix(u.Host, "[") {
			if ip, err := netip.ParseAddr(host); err != nil || !ip.Is6() {
				return "", fmt.Errorf("недопустимый IPv6 хост DoH")
			}
		} else if strings.ContainsAny(host, "[]:") || strings.HasPrefix(host, ".") || strings.Contains(host, "..") {
			return "", fmt.Errorf("недопустимый хост DoH")
		} else if strings.Count(host, ".") == 3 && strings.Trim(host, "0123456789.") == "" && net.ParseIP(host) == nil {
			return "", fmt.Errorf("недопустимый IPv4 хост DoH")
		}
		if p := u.Port(); p != "" {
			if _, err := parsePort(p); err != nil {
				return "", fmt.Errorf("недопустимый порт DoH (допустимы числа от 1 до 65535)")
			}
		}
		return addr, nil
	case "dot":
		if !strings.HasPrefix(addr, "tls://") {
			return "", fmt.Errorf("для DoT нужен адрес tls://хост")
		}
		target := strings.TrimPrefix(addr, "tls://")
		if target == "" || strings.ContainsAny(target, " \t\r\n/?#@") {
			return "", fmt.Errorf("недопустимый адрес DoT")
		}
		if h, port, err := net.SplitHostPort(target); err == nil {
			if _, err := parsePort(port); err != nil {
				return "", fmt.Errorf("недопустимый порт DoT (допустимы числа от 1 до 65535)")
			}
			if err := checkDoTHost(h, strings.HasPrefix(target, "[")); err != nil {
				return "", err
			}
			return addr, nil
		}
		if strings.HasPrefix(target, "[") && strings.HasSuffix(target, "]") {
			inner := target[1 : len(target)-1]
			if err := checkDoTHost(inner, true); err != nil {
				return "", err
			}
			return addr, nil
		}
		if err := checkDoTHost(target, false); err != nil {
			return "", err
		}
		return addr, nil
	default:
		return "", fmt.Errorf("неизвестная группа upstream %q", group)
	}
}

func checkDoTHost(host string, bracketed bool) error {
	if bracketed {
		ip := net.ParseIP(host)
		if ip == nil || ip.To4() != nil || !strings.Contains(host, ":") {
			return fmt.Errorf("недопустимый IPv6 хост DoT")
		}
		return nil
	}
	if strings.ContainsAny(host, "[]:") {
		return fmt.Errorf("недопустимый хост DoT")
	}
	if ip := net.ParseIP(host); ip != nil && ip.To4() != nil {
		return nil
	}
	if strings.Trim(host, "0123456789.") == "" {
		return fmt.Errorf("недопустимый IPv4 хост DoT")
	}
	if _, err := Domain(host); err != nil {
		return fmt.Errorf("недопустимый хост DoT")
	}
	return nil
}

func localUpstream(addr string) (string, error) {
	body := addr
	switch {
	case strings.HasPrefix(addr, "udp://"):
		body = strings.TrimPrefix(addr, "udp://")
	case strings.HasPrefix(addr, "tcp://"):
		body = strings.TrimPrefix(addr, "tcp://")
	}
	host, port, hasPort := strings.Cut(body, ":")
	if ip, err := IPv4(host); err != nil || host != ip {
		return "", fmt.Errorf("для локального upstream нужен IPv4")
	}
	if hasPort {
		if _, err := parsePort(port); err != nil {
			return "", fmt.Errorf("для локального upstream нужен порт от 1 до 65535")
		}
	}
	return addr, nil
}

// Listen проверяет адрес DNS-сервера mosdns (udp_server и tcp_server).
// Порт API 9099 сюда не допускается: API остаётся на loopback отдельно.
func Listen(raw string) (string, error) {
	host, port, err := net.SplitHostPort(strings.TrimSpace(raw))
	if err != nil {
		return "", fmt.Errorf("адрес прослушивания должен быть host:port, получено %q", raw)
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return "", fmt.Errorf("адрес прослушивания должен быть IP, получено %q", raw)
	}
	portNum, err := parsePort(port)
	if err != nil {
		return "", err
	}
	if portNum == apiPortNum {
		return "", fmt.Errorf("порт %d занят API mosdns и через этот инструмент не меняется", apiPortNum)
	}
	normPort := strconv.Itoa(portNum)
	if v4 := ip.To4(); v4 != nil {
		return net.JoinHostPort(v4.String(), normPort), nil
	}
	return net.JoinHostPort(ip.String(), normPort), nil
}

// LoopbackPort возвращает десятичный порт петлевого интерфейса без ведущих нулей.
func LoopbackPort(raw string) (string, bool) {
	host, port, err := net.SplitHostPort(raw)
	if err != nil {
		return "", false
	}
	ip := net.ParseIP(host)
	if !strings.EqualFold(host, "localhost") && (ip == nil || !ip.IsLoopback()) {
		return "", false
	}
	n, err := parsePort(port)
	if err != nil {
		return "", false
	}
	return strconv.Itoa(n), true
}

func parsePort(raw string) (int, error) {
	if raw == "" {
		return 0, fmt.Errorf("недопустимый порт %q", raw)
	}
	for i := 0; i < len(raw); i++ {
		if raw[i] < '0' || raw[i] > '9' {
			return 0, fmt.Errorf("недопустимый порт %q", raw)
		}
	}
	port, err := strconv.Atoi(raw)
	if err != nil || port < 1 || port > 65535 {
		return 0, fmt.Errorf("недопустимый порт %q", raw)
	}
	return port, nil
}

// OneOf проверяет, что значение входит в разрешённый набор.
func OneOf(field, value string, allowed ...string) error {
	for _, item := range allowed {
		if value == item {
			return nil
		}
	}
	return fmt.Errorf("%s должен быть одним из: %s", field, strings.Join(allowed, ", "))
}
