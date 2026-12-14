package auth

import (
	"net"
	"testing"
)

func TestACLDefaultLoopback(t *testing.T) {
	acl, err := ParseACL("")
	if err != nil {
		t.Fatal(err)
	}
	allow := []string{"127.0.0.1", "::1", "::ffff:127.0.0.1"}
	deny := []string{"10.10.10.53", "8.8.8.8", "0.0.0.0", "::2"}
	for _, raw := range allow {
		if !acl.Allow(net.ParseIP(raw)) {
			t.Fatalf("ACL должен пускать %s", raw)
		}
	}
	for _, raw := range deny {
		if acl.Allow(net.ParseIP(raw)) {
			t.Fatalf("ACL пустил %s", raw)
		}
	}
	if acl.Allow(nil) {
		t.Fatal("nil IP прошёл ACL")
	}
}

func TestACLCustomAndRejectWorld(t *testing.T) {
	acl, err := ParseACL("10.10.10.0/24, 127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if !acl.Allow(net.ParseIP("10.10.10.53")) || acl.Allow(net.ParseIP("10.10.11.1")) {
		t.Fatal("пользовательский CIDR разобран неверно")
	}
	for _, raw := range []string{"0.0.0.0/0", "::/0", "::ffff:0.0.0.0/96", "not-a-cidr", ","} {
		if _, err := ParseACL(raw); err == nil {
			t.Fatalf("ParseACL(%q) принят", raw)
		}
	}
}

func TestACLRejectsEmptyEntries(t *testing.T) {
	for _, raw := range []string{",127.0.0.1", "127.0.0.1,", "127.0.0.1,,::1", "127.0.0.1,  ,::1"} {
		acl, err := ParseACL(raw)
		if err == nil || acl.Allow(net.ParseIP("127.0.0.1")) {
			t.Errorf("ParseACL(%q) не отклонил список целиком", raw)
		}
	}
}

func TestIPFromRemoteAddr(t *testing.T) {
	ip, ok := IPFromRemoteAddr("127.0.0.1:54321")
	if !ok || !ip.Equal(net.ParseIP("127.0.0.1")) {
		t.Fatalf("remote addr: %v %v", ip, ok)
	}
	zIP, ok := IPFromRemoteAddr("[fe80::1%eth0]:1234")
	if !ok || !zIP.Equal(net.ParseIP("fe80::1")) {
		t.Fatalf("ipv6 zone addr: %v %v", zIP, ok)
	}
	if _, ok := IPFromRemoteAddr("@"); ok {
		t.Fatal("unix-сокет не должен давать IP")
	}
	if _, ok := IPFromRemoteAddr(""); ok {
		t.Fatal("пустой адрес не должен давать IP")
	}
}
