package store

import "testing"

func TestAttachedHostComment(t *testing.T) {
	const hosts = "cam.home.arpa 10.10.10.18#old 10.10.10.19\r\n"
	if got := GeneratePTR(hosts); got != "18.10.10.10.in-addr.arpa. 300 IN PTR cam.home.arpa.\n" {
		t.Errorf("PTR = %q", got)
	}
	if _, err := MutateHosts(hosts, "add", "cam.home.arpa", "10.10.10.21", false); err == nil {
		t.Error("added a duplicate host")
	}
	got, err := MutateHosts(hosts, "update", "cam.home.arpa", "10.10.10.20", false)
	if err != nil || got != "cam.home.arpa  10.10.10.20#old 10.10.10.19\n" {
		t.Fatalf("updated hosts = %q, err = %v", got, err)
	}
}
