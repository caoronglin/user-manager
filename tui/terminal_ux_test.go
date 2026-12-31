package main

import (
	"fmt"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"strings"
	"testing"
)

func uxModel() model {
	b := NewBackend("/nonexistent/local-test")
	b.Exec = &fakeExecutor{}
	return newInitialModel(b)
}
func uxKey(m model, t tea.KeyType, r ...rune) (model, tea.Cmd) {
	res, c := m.Update(tea.KeyMsg{Type: t, Runes: r})
	return res.(model), c
}
func TestJumpNavigationOnly(t *testing.T) {
	m := uxModel()
	m, _ = uxKey(m, tea.KeyCtrlK)
	m, c := uxKey(m, tea.KeyRunes, []rune("jkl")...)
	if c != nil || !m.jumpOpen || len(m.jumpMatches()) != 0 {
		t.Fatal("empty search")
	}
	m, c = uxKey(m, tea.KeyEnter)
	if c != nil || !m.jumpOpen {
		t.Fatal("empty enters")
	}
	m, _ = uxKey(m, tea.KeyCtrlU)
	m, _ = uxKey(m, tea.KeyRunes, []rune("快照")...)
	m, _ = uxKey(m, tea.KeyEnter)
	if m.jumpOpen || m.activeView != viewBackup {
		t.Fatal("Chinese filter")
	}
}
func TestReaderReachableAtSmallSizes(t *testing.T) {
	m := uxModel()
	m.width, m.height = 60, 20
	m, _ = uxKey(m, tea.KeyRunes, '?')
	top := m.View()
	m, _ = uxKey(m, tea.KeyEnd)
	if m.readerOffset == 0 || m.View() == top || !strings.Contains(m.View(), "鼠标") {
		t.Fatal("bottom unreachable")
	}
	m, _ = uxKey(m, tea.KeyHome)
	if m.View() != top {
		t.Fatal("can't return")
	}
	m, _ = uxKey(m, tea.KeyEsc)
	if m.showHelp {
		t.Fatal("cannot cancel")
	}
}
func TestGuardAndBoundedViews(t *testing.T) {
	for _, sz := range [][2]int{{24, 8}, {45, 18}, {46, 19}, {60, 20}, {80, 24}, {120, 36}} {
		m := uxModel()
		m.width, m.height = sz[0], sz[1]
		for _, view := range []viewID{viewDashboard, viewUsers, viewBackup, viewSSH, viewSMB, viewMonitor, viewLogs, viewActions, viewReports} {
			m.activeView = view
			s := m.View()
			if lipgloss.Width(s) > m.width || lipgloss.Height(s) > m.height {
				t.Fatalf("%v view %v actual %dx%d", sz, view, lipgloss.Width(s), lipgloss.Height(s))
			}
		}
		if m.smallTerminal() {
			m, c := uxKey(m, tea.KeyRunes, 'p')
			if c != nil || m.modal != modalNone {
				t.Fatal("hidden command")
			}
			continue
		}
		m, _ = uxKey(m, tea.KeyCtrlK)
		if lipgloss.Width(m.View()) > m.width || lipgloss.Height(m.View()) > m.height {
			t.Fatal("navigation overflow", sz)
		}
	}
}
func TestSSHPolicyNeedsExplicitConfirmation(t *testing.T) {
	for _, v := range []viewID{viewDashboard, viewSSH} {
		m := uxModel()
		m.activeView = v
		k := 's'
		if v == viewSSH {
			k = 'p'
		}
		m, c := uxKey(m, tea.KeyRunes, k)
		if c != nil || m.modal != modalSSHPolicy {
			t.Fatal("should open confirmation only")
		}
		m, c = uxKey(m, tea.KeyEnter)
		if c != nil || m.modalErr == "" {
			t.Fatal("empty must block")
		}
		m, _ = uxKey(m, tea.KeyEsc)
		if m.modal != modalNone {
			t.Fatal("cancel")
		}
	}
}
func TestMouseHitboxesMirrorRenderedText(t *testing.T) {
	for _, wh := range [][2]int{{80, 24}, {81, 25}, {120, 36}} {
		m := uxModel()
		m.width, m.height = wh[0], wh[1]
		m = m.openModal(modalCreateUser, "新建用户", "提示", "", modalFieldSpec{label: "用户名"}, modalFieldSpec{label: "密码", secret: true})
		click := func(s string, xoff int) {
			t.Helper()
			for y, ln := range strings.Split(stripANSI(m.View()), "\n") {
				if idx := strings.Index(ln, s); idx >= 0 {
					x := lipgloss.Width(ln[:idx]) + xoff
					got, _ := m.Update(tea.MouseMsg{X: x, Y: y, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
					m = got.(model)
					return
				}
			}
			t.Fatalf("not visible: %q %v", s, wh)
		}
		click("Ctrl+G", 0)
		if m.modalErr != "" || m.inputFocus != 0 || m.modal != modalCreateUser {
			t.Fatal("hint executed action")
		}
		click("[Enter]", 1)
		if m.inputFocus != 1 || m.modalErr != "" {
			t.Fatal("click did not follow keyboard next")
		}
		click("[Esc]", 1)
		if m.modal != modalNone {
			t.Fatal("cancel did not hit")
		}
	}
}
func TestNoSilentPasswordTruncation(t *testing.T) {
	m := uxModel()
	m = m.openModal(modalSetPassword, "test", "", "alice", modalFieldSpec{secret: true})
	pwd := strings.Repeat("abc ", 40)
	m, _ = uxKey(m, tea.KeyRunes, []rune(pwd)...)
	if m.inputs[0].Value() != pwd {
		t.Fatal("password truncated")
	}
	if strings.Contains(stripANSI(m.View()), "abc") {
		t.Fatal("unmasked")
	}
	m, _ = uxKey(m, tea.KeyEsc)
	for _, v := range m.inputs {
		if v.Value() != "" {
			t.Fatal("stale secret")
		}
	}
}
func TestUnknownSSHPolicyIsNotAConfiguredDefault(t *testing.T) {
	m := uxModel()
	s := stripANSI(m.renderSSHView(70, 25))
	if strings.Contains(s, "阈值=3次") || !strings.Contains(s, "未确认") {
		t.Fatal(fmt.Sprintf("unexpected: %s", s))
	}
}
