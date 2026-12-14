package validate

import (
	"strings"
	"testing"
)

func TestRejectedUpstreamDoesNotEchoInput(t *testing.T) {
	const marker = "private-marker"
	for _, tc := range []struct{ group, addr string }{
		{"doh", "https://user:" + marker + "@dns.example/query"},
		{"doh", "https://dns.example:65536/path?key=" + marker},
		{"doh", "https://dns.example/path\n" + marker},
		{"dot", "tls://dns.example:" + marker},
		{"dot", "tls://user:" + marker + "@dns.example"},
		{"local", "tcp://192.0.2.1:" + marker},
		{"ad", marker + ":53"},
		{"router", "https://dns.example/" + marker},
	} {
		if _, err := UpstreamAddr(tc.group, tc.addr); err == nil || strings.Contains(err.Error(), marker) {
			t.Errorf("%s: ожидался отказ без отражения входных данных", tc.group)
		}
	}
	if _, err := DialAddr(marker); err == nil || strings.Contains(err.Error(), marker) {
		t.Error("dial_addr: ожидался отказ без отражения входных данных")
	}
}

func TestLocalUpstreamRejectsNonIPv4Endpoints(t *testing.T) {
	for _, group := range []string{"local", "router", "ad"} {
		for _, addr := range []string{
			"tcp:// 192.0.2.1", "udp://192.0.2.1\t:53", "192.0.2.1 :53",
			"[192.0.2.1]:53", "tcp://::ffff:192.0.2.1", "[::ffff:192.0.2.1]:53",
		} {
			if _, err := UpstreamAddr(group, addr); err == nil {
				t.Errorf("%s: принят адрес %q", group, addr)
			}
		}
		for _, addr := range []string{"192.0.2.1", "tcp://192.0.2.1:53", "udp://192.0.2.1:5353"} {
			if got, err := UpstreamAddr(group, addr); err != nil || got != addr {
				t.Errorf("%s: проверка %q вернула %q, %v", group, addr, got, err)
			}
		}
	}
}

func TestDomainLengthExcludesRulePrefix(t *testing.T) {
	name := strings.Repeat(strings.Repeat("a", 63)+".", 3) + strings.Repeat("b", 61)
	for _, prefix := range []string{"", "domain:", "full:", "keyword:"} {
		rule := prefix + name
		if got, err := Domain(rule); err != nil || got != rule {
			t.Errorf("%q: имя длиной 253 не принято: %v", prefix, err)
		}
		if _, err := Domain(rule + "c"); err == nil {
			t.Errorf("%q: принято имя длиной 254", prefix)
		}
		if _, err := Domain(prefix + strings.Repeat("a", 64) + ".test"); err == nil {
			t.Errorf("%q: принята метка длиной 64", prefix)
		}
	}
}

func TestDomain(t *testing.T) {
	ok := []string{"example.com", "aqara.com", "domain:example.com", "full:wb.home.arpa", "keyword:ads"}
	for _, name := range ok {
		if _, err := Domain(name); err != nil {
			t.Fatalf("Domain(%q): %v", name, err)
		}
	}
	bad := []string{"", " ", "regexp:.*", "a b.com", "ex..ample.com", "#comment", "https://example.com"}
	for _, name := range bad {
		if _, err := Domain(name); err == nil {
			t.Fatalf("Domain(%q) принял недопустимое имя", name)
		}
	}
}

func TestIPv4AndCIDR(t *testing.T) {
	if got, err := IPv4("10.10.10.2"); err != nil || got != "10.10.10.2" {
		t.Fatalf("IPv4: %q %v", got, err)
	}
	for _, raw := range []string{"2001:db8::1", "10.10.10.2/32", "0.0.0.0", "not-an-ip"} {
		if _, err := IPv4(raw); err == nil {
			t.Fatalf("IPv4(%q) принят", raw)
		}
	}
	if _, err := CIDRv4("10.10.10.0/24"); err != nil {
		t.Fatal(err)
	}
	for _, raw := range []string{"0.0.0.0/0", "10.10.10.2", "2001:db8::/32"} {
		if _, err := CIDRv4(raw); err == nil {
			t.Fatalf("CIDRv4(%q) принят", raw)
		}
	}
}

func TestUpstreamAndListen(t *testing.T) {
	if _, err := UpstreamAddr("local", "10.10.10.1"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("local", "tcp://77.88.8.8"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("ad", "172.16.50.1"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("doh", "https://cloudflare-dns.com/dns-query"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("dot", "tls://dns.quad9.net"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("dot", "tls://dns.quad9.net:853"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("dot", "tls://1.1.1.1:853"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("dot", "tls://[::1]"); err != nil {
		t.Fatal(err)
	}
	if _, err := UpstreamAddr("dot", "tls://[::1]:853"); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ group, addr string }{
		{"local", "https://example/dns-query"},
		{"doh", "http://example/dns-query"},
		{"doh", "https://:443/dns-query"},
		{"doh", "https://dns.example:99999/dns-query"},
		{"dot", "10.0.0.1"},
		{"dot", "tls://user@dns.quad9.net"},
		{"dot", "tls://dns.quad9.net\n"},
		{"dot", "tls://dns.quad9.net:99999"},
		{"dot", "tls://dns.quad9.net:+853"},
		{"dot", "tls://999.999.999.999"},
		{"dot", "tls://::1"},
		{"dot", "tls://[1.1.1.1]"},
		{"dot", "tls://[1.1.1.1]:853"},
		{"dot", "tls://dns.quad9.net]"},
		{"dot", "tls://domain:dns.quad9.net"},
		{"ad", "https://example.com/dns-query"},
		{"other", "10.0.0.1"},
	} {
		if _, err := UpstreamAddr(tc.group, tc.addr); err == nil {
			t.Fatalf("UpstreamAddr(%s, %s) принят", tc.group, tc.addr)
		}
	}
	if _, err := Listen("0.0.0.0:53"); err != nil {
		t.Fatal(err)
	}
	if got, err := Listen("10.10.10.53:0053"); err != nil || got != "10.10.10.53:53" {
		t.Fatalf("Listen normalize: %q %v", got, err)
	}
	for _, raw := range []string{"0.0.0.0:9099", "0.0.0.0:09099", "0.0.0.0:+9099", "dns:53", ":53", "10.10.10.53"} {
		if _, err := Listen(raw); err == nil {
			t.Fatalf("Listen(%q) принят", raw)
		}
	}
	for _, raw := range []string{"127.0.0.1:9099", "[::1]:09099", "localhost:9099"} {
		if port, ok := LoopbackPort(raw); !ok || port != "9099" {
			t.Errorf("LoopbackPort(%q) = %q, %v", raw, port, ok)
		}
	}
	if _, ok := LoopbackPort("0.0.0.0:53"); ok {
		t.Fatal("принят внешний адрес API")
	}
}

func TestDoHAuthority(t *testing.T) {
	for _, host := range []string{"dns.example:", "[::1]:", "2001:db8::1", "[dns.example]", "[192.0.2.1]", "dns..example", "999.999.999.999"} {
		if _, err := UpstreamAddr("doh", "https://"+host+"/dns-query"); err == nil {
			t.Errorf("принят некорректный адрес DoH %q", host)
		}
	}
	for _, host := range []string{"dns.example", "dns.example.:443", "[2001:db8::1]:8443", "192.0.2.1", "пример.рф"} {
		addr := "https://" + host + "/dns-query"
		if got, err := UpstreamAddr("doh", addr); err != nil || got != addr {
			t.Errorf("UpstreamAddr(%q) = %q, %v", addr, got, err)
		}
	}
}
