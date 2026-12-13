package store

import "testing"

func TestEditRulesWithAttachedComments(t *testing.T) {
	const networks = "10.10.10.0/24#home\n192.0.2.0/24#guest\n"
	if _, err := MutatePTRNet(networks, "add", "10.10.10.0/24"); err == nil {
		t.Error("added duplicate PTR network")
	}
	if got, err := MutatePTRNet(networks, "delete", "10.10.10.0/24"); err != nil || got != "192.0.2.0/24#guest\n" {
		t.Errorf("networks = %q, err = %v", got, err)
	}
	if got, err := MutateRule("time.example#clock\n", "remove", "time.example"); err != nil || got != "" {
		t.Errorf("rules = %q, err = %v", got, err)
	}
}
