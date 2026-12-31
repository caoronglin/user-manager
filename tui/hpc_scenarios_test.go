package main

import (
	"strings"
	"testing"
)

func TestManualPasswordPreserved(t *testing.T) {
	fx := &fakeExecutor{}
	b := Backend{Root: "/tmp/project", Exec: fx}
	pass := " q:; "
	if _, err := b.UserSetPassword("Alice", pass); err != nil {
		t.Fatal(err)
	}
	if len(fx.stdins) != 1 || fx.stdins[0] != pass+"\n" {
		t.Fatal("password was altered before transmission")
	}
	for _, candidate := range []string{"", "a\nb", "a\rb", "a\x00b"} {
		if ValidatePassword(candidate) == nil {
			t.Fatal("invalid input accepted")
		}
	}
	for _, args := range fx.calls {
		if strings.Contains(strings.Join(args, " "), pass) {
			t.Fatal("secret leaked into argv")
		}
	}
}

func TestGeneratedPassword(t *testing.T) {
	a, e := GeneratePassword()
	b, f := GeneratePassword()
	if e != nil || f != nil || len(a) != 35 || len(b) != 35 || a == b || ValidatePassword(a) != nil {
		t.Fatal("random generation failed")
	}
}
