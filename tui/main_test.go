package main

import (
	"errors"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

type fakeExecutor struct {
	calls  [][]string
	stdout map[string]string
	stderr map[string]string
	errs   map[string]error
}

func (f *fakeExecutor) Run(args ...string) (string, string, error) {
	return f.RunWithStdin("", args...)
}

func (f *fakeExecutor) RunWithStdin(_ string, args ...string) (string, string, error) {
	f.calls = append(f.calls, args)
	key := strings.Join(args, " ")
	patterns := make(map[string]struct{})
	for p := range f.stdout {
		patterns[p] = struct{}{}
	}
	for p := range f.stderr {
		patterns[p] = struct{}{}
	}
	for p := range f.errs {
		patterns[p] = struct{}{}
	}
	for p := range patterns {
		if strings.Contains(key, p) {
			return f.stdout[p], f.stderr[p], f.errs[p]
		}
	}
	return "", "", nil
}

func TestBackendLoadUsersAndDoctor(t *testing.T) {
	fx := &fakeExecutor{
		stdout: map[string]string{
			"rl-doctor.sh --json": `{"summary":{"pass":10,"warn":1,"fail":0},"checks":[{"status":"ok","check":"cmd:zstd","detail":"/usr/bin/zstd"}]}`,
			"rl-user-list.sh --plain": strings.Join([]string{
				"alice\t1001\t/mnt/data1/alice\t/bin/bash\tactive\talice,lab",
				"bob\t1002\t/mnt/data1/bob\t/usr/sbin/nologin\tdisabled\tbob",
			}, "\n"),
		},
	}
	b := &Backend{Root: "/opt/um", Exec: fx}

	rep, raw, err := b.LoadDoctor()
	if err != nil || raw != "" {
		t.Fatalf("unexpected doctor error=%v raw=%q", err, raw)
	}
	if rep.Summary.Pass != 10 || len(rep.Checks) != 1 || rep.Checks[0].Check != "cmd:zstd" {
		t.Fatalf("unexpected doctor report: %+v", rep)
	}

	users, err := b.LoadUsers()
	if err != nil {
		t.Fatalf("unexpected LoadUsers err: %v", err)
	}
	if len(users) != 2 || users[0].Username != "alice" || users[1].Status != "disabled" {
		t.Fatalf("unexpected users slice: %+v", users)
	}
}

func TestSSH3StrikeMessagePropagatedInTUI(t *testing.T) {
	banMsg := "已失败3次，该IP将被封禁5分钟"
	fx := &fakeExecutor{
		stderr: map[string]string{
			"record-failure 203.0.113.9": banMsg,
		},
		errs: map[string]error{
			"record-failure 203.0.113.9": errors.New("exit status 1"),
		},
	}
	b := &Backend{Root: "/opt/um", Exec: fx}
	out, err := b.SSHRecordFailure("203.0.113.9")
	if err == nil {
		t.Fatal("expected non-nil error after 3rd SSH failure")
	}
	if out != banMsg {
		t.Fatalf("expected exact ban message %q, got %q", banMsg, out)
	}
}

func TestBubbleTeaModelNavigationAndBackupFormatToggle(t *testing.T) {
	fx := &fakeExecutor{}
	b := &Backend{Root: "/opt/um", Exec: fx}
	m := newInitialModel(b)
	m.width = 120
	m.height = 36

	// Switch to Backup view via key '3'
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("3")})
	m = next.(model)
	if m.activeView != viewBackup {
		t.Fatalf("expected viewBackup, got %v", m.activeView)
	}

	// Cycle compression format via 'f': zstd -> squashfs -> cram
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("f")})
	m = next.(model)
	if m.backupFormats[m.backupFmtIdx] != "squashfs" {
		t.Fatalf("expected squashfs after 1 toggle, got %s", m.backupFormats[m.backupFmtIdx])
	}
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("f")})
	m = next.(model)
	if m.backupFormats[m.backupFmtIdx] != "cram" {
		t.Fatalf("expected cram after 2 toggles, got %s", m.backupFormats[m.backupFmtIdx])
	}

	// Render view should include SSH banner phrase cleanly on viewSSH
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("4")})
	m = next.(model)
	viewOut := m.View()
	if !strings.Contains(viewOut, "已失败3次，该IP将被封禁5分钟") {
		t.Fatalf("expected SSH view to render 3-strike ban notice, got:\n%s", viewOut)
	}
}
