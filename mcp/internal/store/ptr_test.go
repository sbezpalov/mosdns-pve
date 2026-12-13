package store

import "testing"

func TestLocalNamesZoneRecords(t *testing.T) {
	records := `  ; a comment with spaces
$ORIGIN home.arpa. ; zone
short.home.arpa. TXT "ok"
hash.home.arpa. TXT "#"
long.home.arpa. 300 IN TXT "a;b" ; comment
`
	want := "full:short.home.arpa\nfull:hash.home.arpa\nfull:long.home.arpa\n"
	if got := GenerateLocalNames("", "", records); got != want {
		t.Fatalf("local names = %q, want %q", got, want)
	}
}
