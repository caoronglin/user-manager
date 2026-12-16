package main

import (
	"errors"
	"go/parser"
	"go/token"
	"strings"
	"sync"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/mattn/go-runewidth"
)

type fakeExecutor struct {
	mu     sync.Mutex
	calls  [][]string
	stdins []string
	stdout map[string]string
	stderr map[string]string
	errs   map[string]error
}

func (f *fakeExecutor) Run(args ...string) (string, string, error) {
	return f.RunWithStdin("", args...)
}

func (f *fakeExecutor) RunWithStdin(stdin string, args ...string) (string, string, error) {
	f.mu.Lock()
	f.calls = append(f.calls, args)
	f.stdins = append(f.stdins, stdin)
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
			out, errOut, err := f.stdout[p], f.stderr[p], f.errs[p]
			f.mu.Unlock()
			return out, errOut, err
		}
	}
	f.mu.Unlock()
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

func TestUserCreateUsesPasswordStdinNotArgv(t *testing.T) {
	fx := &fakeExecutor{}
	b := &Backend{Root: "/opt/um", Exec: fx}
	secret := "S3cr3t!Pass#2026"

	_, err := b.UserCreate("alice", secret, "/mnt/data1/alice", false)
	if err != nil {
		t.Fatalf("unexpected UserCreate err: %v", err)
	}
	if len(fx.calls) != 1 {
		t.Fatalf("expected 1 call, got %d", len(fx.calls))
	}
	joinedArgs := strings.Join(fx.calls[0], " ")
	if strings.Contains(joinedArgs, secret) {
		t.Fatalf("password leaked into process argv: %s", joinedArgs)
	}
	if !strings.Contains(joinedArgs, "--password-stdin") {
		t.Fatalf("expected --password-stdin flag in argv: %s", joinedArgs)
	}
	if fx.stdins[0] != secret+"\n" {
		t.Fatalf("expected password on stdin, got %q", fx.stdins[0])
	}
}

func TestValidatorsRejectMaliciousInputs(t *testing.T) {
	if err := ValidateUsername("alice_01"); err != nil {
		t.Fatalf("expected valid username, got %v", err)
	}
	for _, bad := range []string{"", "-rf", "root;id", "../etc", "Alice", "a\nb"} {
		if err := ValidateUsername(bad); err == nil {
			t.Fatalf("expected ValidateUsername(%q) to fail", bad)
		}
	}

	if err := ValidateIP("203.0.113.9"); err != nil {
		t.Fatalf("expected valid IPv4, got %v", err)
	}
	if err := ValidateIP("2001:db8::1"); err != nil {
		t.Fatalf("expected valid IPv6, got %v", err)
	}
	for _, bad := range []string{"", ".", "..", "999.1.1.1", "1.2.3.4;rm", "1.2.3.4%eth0"} {
		if err := ValidateIP(bad); err == nil {
			t.Fatalf("expected ValidateIP(%q) to fail", bad)
		}
	}

	if err := ValidateQuota("100G"); err != nil {
		t.Fatalf("expected valid quota, got %v", err)
	}
	for _, bad := range []string{"", "0G", "-10G", "100G;id", "abc"} {
		if err := ValidateQuota(bad); err == nil {
			t.Fatalf("expected ValidateQuota(%q) to fail", bad)
		}
	}

	if err := ValidateCPUQuota("200%"); err != nil {
		t.Fatalf("expected valid CPUQuota, got %v", err)
	}
	for _, bad := range []string{"", "0%", "200%\nExecStart=/bin/sh", "fast"} {
		if err := ValidateCPUQuota(bad); err == nil {
			t.Fatalf("expected ValidateCPUQuota(%q) to fail", bad)
		}
	}

	if err := ValidateMemoryLimit("32G"); err != nil {
		t.Fatalf("expected valid MemoryLimit, got %v", err)
	}
	for _, bad := range []string{"", "32G\nCPUQuota=1%", "-8G", "32GB"} {
		if err := ValidateMemoryLimit(bad); err == nil {
			t.Fatalf("expected ValidateMemoryLimit(%q) to fail", bad)
		}
	}

	if err := ValidateHomeDir("/mnt/data1/alice"); err != nil {
		t.Fatalf("expected valid home dir, got %v", err)
	}
	for _, bad := range []string{"relative/path", "/mnt/../etc/passwd", "/mnt/a b"} {
		if err := ValidateHomeDir(bad); err == nil {
			t.Fatalf("expected ValidateHomeDir(%q) to fail", bad)
		}
	}

	if err := ValidateReason("离职归档"); err != nil {
		t.Fatalf("expected valid reason, got %v", err)
	}
	if err := ValidateReason("line1\nline2"); err == nil {
		t.Fatal("expected ValidateReason with newline to fail")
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
	if !strings.Contains(viewOut, "SSH 防爆破守卫") {
		t.Fatalf("expected SSH view to render 3-strike ban notice, got:\n%s", viewOut)
	}
}

func TestUsersViewQuotaKeybindingAndHelpOverlay(t *testing.T) {
	fx := &fakeExecutor{}
	b := &Backend{Root: "/opt/um", Exec: fx}
	m := newInitialModel(b)
	m.width = 120
	m.height = 36
	m.activeView = viewUsers
	m.users = []ManagedUser{
		{Username: "alice", UID: "1001", Home: "/mnt/data1/alice", Shell: "/bin/bash", Status: "active", Groups: "alice"},
	}

	// Pressing 'g' in viewUsers must open modalSetQuota (previously broken by 'q' quit conflict)
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("g")})
	m = next.(model)
	if m.modal != modalSetQuota {
		t.Fatalf("expected modalSetQuota on 'g', got %v", m.modal)
	}

	// Submitting invalid quota must keep modal open and set inline modalErr
	m.inputs[0].SetValue("bad_quota")
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = next.(model)
	if m.modal != modalSetQuota {
		t.Fatalf("expected modalSetQuota to remain open on validation error, got %v", m.modal)
	}
	if m.modalErr == "" {
		t.Fatal("expected inline modalErr to be populated on invalid quota")
	}

	// Esc closes modal, second Esc returns to Dashboard
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = next.(model)
	if m.modal != modalNone {
		t.Fatalf("expected modalNone after Esc, got %v", m.modal)
	}
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = next.(model)
	if m.activeView != viewDashboard {
		t.Fatalf("expected viewDashboard after Esc from viewUsers, got %v", m.activeView)
	}

	// '?' toggles help overlay
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("?")})
	m = next.(model)
	if !m.showHelp {
		t.Fatal("expected showHelp=true after '?'")
	}
	if !strings.Contains(m.View(), "快捷键与操作指南") {
		t.Fatal("expected help overlay text in View()")
	}
}

func TestCJKWidthPaddingAndTruncation(t *testing.T) {
	padded := padRightWidth("中文A", 8)
	if w := runewidth.StringWidth(padded); w != 8 {
		t.Fatalf("expected display width 8, got %d for %q", w, padded)
	}
	trunc := truncateWidth("这是一个非常长的中文标题", 10)
	if w := runewidth.StringWidth(trunc); w > 10 {
		t.Fatalf("expected truncated width <= 10, got %d for %q", w, trunc)
	}
	if !strings.HasSuffix(trunc, "…") {
		t.Fatalf("expected ellipsis suffix in %q", trunc)
	}
}

func TestReportsViewNavigationAndMarkdownExport(t *testing.T) {
	fx := &fakeExecutor{
		stdout: map[string]string{
			"rl-ops-center.sh report-summary": "# 运维巡检报告\n主机名称: lab-01",
			"rl-ops-center.sh report-quota":   "## 磁盘与配额报告\ndata01 正常",
			"rl-ops-center.sh report-export":  "已导出纯文本 Markdown 运维报告: /tmp/ops_report.md",
		},
	}
	b := &Backend{Root: "/opt/um", Exec: fx}
	m := newInitialModel(b)
	m.width = 120
	m.height = 36

	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("9")})
	m = next.(model)
	if m.activeView != viewReports {
		t.Fatalf("expected viewReports on '9', got %v", m.activeView)
	}
	if !strings.Contains(m.View(), "运维巡检报告") {
		t.Fatalf("expected native TUI report header, got:\n%s", m.View())
	}

	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("d")})
	m = next.(model)
	if m.reportTab != 1 {
		t.Fatalf("expected reportTab=1 on 'd', got %d", m.reportTab)
	}
	out := b.LoadReport(1)
	if !strings.Contains(out, "磁盘与配额报告") {
		t.Fatalf("unexpected quota report output: %q", out)
	}

	expOut, err := b.ExportReportMarkdown()
	if err != nil || !strings.Contains(expOut, ".md") || strings.Contains(expOut, ".html") {
		t.Fatalf("expected markdown export without html, got out=%q err=%v", expOut, err)
	}
}

func TestDualQuotaAndStorageVisualAndGPUPreset(t *testing.T) {
	fx := &fakeExecutor{
		stdout: map[string]string{
			"rl-user-quota.sh --dual alice":                 "1073741824:10737418240:2147483648:1073741824:/mnt/data01/alice:/mnt/data01",
			"rl-user-quota.sh --storage-tsv":                "data01\t/mnt/data01\tmounted\t100000000000\t45000000000\t55000000000\t45\tactive",
			"rl-ops-center.sh gpu-apply alice single-gpu 0": "已为用户 alice 应用 GPU 预设策略: single-gpu",
			"rl-ops-center.sh report-jobs":                  "## 作业与计算负载统计\nUSER PROCS",
		},
	}
	b := &Backend{Root: "/opt/um", Exec: fx}

	dq := b.LoadUserQuota("alice")
	if !strings.Contains(dq, "配额计费(UID)") || !strings.Contains(dq, "目录实际占用") || !strings.Contains(dq, "异属主文件占用") {
		t.Fatalf("expected dual quota with foreign-owner warning, got: %s", dq)
	}

	st := b.LoadStorageVisual()
	if !strings.Contains(st, "data01") || !strings.Contains(st, "45%") {
		t.Fatalf("expected storage visual bar for data01, got: %s", st)
	}

	gpuOut, err := b.ApplyGPUPreset("alice", "single-gpu", "0")
	if err != nil || !strings.Contains(gpuOut, "single-gpu") {
		t.Fatalf("unexpected ApplyGPUPreset result: out=%q err=%v", gpuOut, err)
	}
	if _, err := b.ApplyGPUPreset("alice", "invalid-preset", "0"); err == nil {
		t.Fatal("expected ApplyGPUPreset to reject invalid preset")
	}

	jobsOut := b.LoadReport(4)
	if !strings.Contains(jobsOut, "作业与计算负载统计") {
		t.Fatalf("unexpected jobs report: %q", jobsOut)
	}
}

// TestStrictMVUAndFrontendBackendIsolation statically verifies via Go AST that:
// 1. Only runner.go (the isolated Backend adapter) may import os/exec or syscall.
// 2. The MVU frontend files (model.go, update.go, views.go, styles.go) never import os/exec, os, or net/http.
// 3. Responsibilities are strictly split: model.go (Model/Init), update.go (Update), views.go (View), runner.go (Backend).
func TestStrictMVUAndFrontendBackendIsolation(t *testing.T) {
	fset := token.NewFileSet()
	forbiddenInFrontend := map[string]bool{
		`"os/exec"`:  true,
		`"syscall"`:  true,
		`"net/http"`: true,
		`"os"`:       true,
	}
	frontendFiles := []string{"model.go", "update.go", "views.go", "mouse.go", "styles.go"}
	for _, fname := range frontendFiles {
		f, err := parser.ParseFile(fset, fname, nil, parser.ImportsOnly)
		if err != nil {
			t.Fatalf("parse %s: %v", fname, err)
		}
		for _, imp := range f.Imports {
			if forbiddenInFrontend[imp.Path.Value] {
				t.Errorf("MVU/isolation violation: %s must not import %s (isolate OS/exec I/O in runner.go)", fname, imp.Path.Value)
			}
		}
	}
	// main.go may import os (for os.Exit) but must never import os/exec or syscall.
	mf, err := parser.ParseFile(fset, "main.go", nil, parser.ImportsOnly)
	if err != nil {
		t.Fatalf("parse main.go: %v", err)
	}
	for _, imp := range mf.Imports {
		if imp.Path.Value == `"os/exec"` || imp.Path.Value == `"syscall"` {
			t.Errorf("MVU/isolation violation: main.go must not import %s", imp.Path.Value)
		}
	}
}

func TestMouseNavigationSelectionTabsAndModal(t *testing.T) {
	b := NewBackend("/tmp/fake-root")
	b.Exec = &fakeExecutor{}
	m := newInitialModel(b)
	m.width = 120
	m.height = 40
	m.resizeViewport()
	m.users = []ManagedUser{
		{Username: "alice", UID: "1001", Status: "active", Home: "/home/alice"},
		{Username: "bob", UID: "1002", Status: "active", Home: "/home/bob"},
		{Username: "carol", UID: "1003", Status: "disabled", Home: "/home/carol"},
	}

	// 1. Wide sidebar click -> viewUsers (index 1 => y=6)
	res, _ := m.Update(tea.MouseMsg{X: 5, Y: 6, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
	m = res.(model)
	if m.activeView != viewUsers {
		t.Fatalf("expected sidebar click to switch to viewUsers, got %v", m.activeView)
	}

	// 2. Click second user row (bob) in viewUsers: by=2, border=2, title=3, hdr=4, sep=5, row0=6, row1=7
	res, _ = m.Update(tea.MouseMsg{X: 30, Y: 7, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
	m = res.(model)
	if m.userCursor != 1 {
		t.Fatalf("expected userCursor=1 after clicking row 1, got %d", m.userCursor)
	}

	// 3. Mouse wheel down in viewUsers moves cursor to 2 (carol)
	res, _ = m.Update(tea.MouseMsg{X: 30, Y: 6, Button: tea.MouseButtonWheelDown, Action: tea.MouseActionPress})
	m = res.(model)
	if m.userCursor != 2 {
		t.Fatalf("expected userCursor=2 after wheel down, got %d", m.userCursor)
	}

	// 4. Compact mode top tab click -> viewBackup (index 2)
	m.width = 80
	m.resizeViewport()
	tab0W := lipgloss.Width(tabItemStyle.Render(navCompactLabels[0]))
	tab1W := lipgloss.Width(tabItemStyle.Render(navCompactLabels[1]))
	res, _ = m.Update(tea.MouseMsg{X: tab0W + tab1W + 1, Y: 2, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
	m = res.(model)
	if m.activeView != viewBackup {
		t.Fatalf("expected compact tab click to switch to viewBackup, got %v", m.activeView)
	}

	// 5. Click format chip "squashfs" (index 1) in viewBackup
	m.width = 120
	m.resizeViewport()
	bx, by := m.bodyOrigin()
	prefixW := lipgloss.Width("  当前归档格式 (按 f 切换): ")
	fmt0W := lipgloss.Width(tabActiveStyle.Render(m.backupFormats[0]))
	res, _ = m.Update(tea.MouseMsg{X: bx + 2 + prefixW + fmt0W + 2, Y: by + 3, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
	m = res.(model)
	if m.backupFormats[m.backupFmtIdx] != "squashfs" {
		t.Fatalf("expected backup format squashfs after click, got %s", m.backupFormats[m.backupFmtIdx])
	}

	// 6. Help overlay closes on left click
	m.showHelp = true
	res, _ = m.Update(tea.MouseMsg{X: 10, Y: 10, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
	m = res.(model)
	if m.showHelp {
		t.Fatalf("expected help overlay to close on left click")
	}

	// 7. Modal closes when clicking outside box
	m = m.openModal(modalFilterUsers, "搜索过滤用户", "hint", "", modalFieldSpec{label: "关键词"})
	res, _ = m.Update(tea.MouseMsg{X: 0, Y: 0, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress})
	m = res.(model)
	if m.modal != modalNone {
		t.Fatalf("expected modal to close when clicking outside, got %v", m.modal)
	}
}

func TestAllViewsFitTerminalBoundsWithoutOverflow(t *testing.T) {
	b := NewBackend("/tmp/fake-root")
	b.Exec = &fakeExecutor{}
	m := newInitialModel(b)
	m.toast = "已导出纯文本 Markdown 运维报告: /tmp/very/long/path/ops_report_20261209_183612.md"
	m.users = []ManagedUser{
		{Username: "alice", UID: "1001", Status: "active", Home: "/mnt/data01/alice", Shell: "/bin/bash", Groups: "users,sudo"},
	}
	m.backupList = strings.Repeat("─", 80) + "\nalice 2026-12-09 1.2GiB\n"
	m.backupSched = strings.Repeat("─", 80) + "\n02:30 /usr/local/bin/backup.sh alice\n"
	m.sshSnap = SSHSnapshot{
		PolicyLine:  "阈值=3次/300s, 封禁=300s",
		SummaryText: "source=file-parse\nPermitRootLogin=no\nPasswordAuthentication=no",
		FailuresRaw: strings.Repeat("2026-12-08T11:33:21.950240+08:00 rlcao-ubuntu sudo: pam_unix(sudo:auth): authentication failure; logname=rlcao uid=1000 euid=0 tty=/dev/pts/2 ruser=rlcao rhost= user=rlcao\n", 25),
	}
	longReport := "# 运维巡检报告\n" + strings.Repeat("─", 80) + "\n" + strings.Repeat("data01  100G  20G  80G  20%  ● 正常\n", 40)
	m.smbText = longReport
	m.monitorText = longReport
	m.logsText = longReport
	m.actionsText = longReport
	m.reportText = longReport

	sizes := []struct{ w, h int }{{80, 24}, {100, 30}, {120, 36}, {160, 45}}
	for _, sz := range sizes {
		m.width = sz.w
		m.height = sz.h
		for v := viewDashboard; v <= viewReports; v++ {
			m.activeView = v
			m.resizeViewport()
			m.syncViewportContent()
			rendered := m.View()
			lines := strings.Split(rendered, "\n")
			if len(lines) > sz.h {
				t.Errorf("size %dx%d view %d overflowed height: got %d lines > %d", sz.w, sz.h, v, len(lines), sz.h)
			}
			if !strings.Contains(lines[0], "USER-MANAGER") {
				t.Errorf("size %dx%d view %d pushed header off line 0: %q", sz.w, sz.h, v, lines[0])
			}
			for li, ln := range lines {
				if w := lipgloss.Width(ln); w > sz.w {
					t.Errorf("size %dx%d view %d line %d overflowed width: got %d > %d", sz.w, sz.h, v, li, w, sz.w)
				}
			}
		}
		// Also verify modal overlay fits within bounds
		mModal := m.openModal(modalFilterUsers, "搜索过滤用户", "按用户名 / 路径 / 状态 / 用户组筛选", "",
			modalFieldSpec{label: "关键词", placeholder: "alice / active / lab"})
		mModal.width = sz.w
		mModal.height = sz.h
		mRendered := mModal.View()
		mLines := strings.Split(mRendered, "\n")
		if len(mLines) > sz.h {
			t.Errorf("size %dx%d modal overflowed height: %d > %d", sz.w, sz.h, len(mLines), sz.h)
		}
		for li, ln := range mLines {
			if w := lipgloss.Width(ln); w > sz.w {
				t.Errorf("size %dx%d modal line %d overflowed width: %d > %d", sz.w, sz.h, li, w, sz.w)
			}
		}
	}
}

func TestValidateBackupFormatAndGPUIDs(t *testing.T) {
	for _, valid := range []string{"zstd", "squashfs", "cram", "xz", "rsync"} {
		if err := ValidateBackupFormat(valid); err != nil {
			t.Errorf("expected valid format %q, got %v", valid, err)
		}
	}
	for _, invalid := range []string{"", "tar", "zip", "--evil"} {
		if err := ValidateBackupFormat(invalid); err == nil {
			t.Errorf("expected error for format %q", invalid)
		}
	}
	for _, valid := range []string{"", "0", "0,1,2"} {
		if err := ValidateGPUIDs(valid); err != nil {
			t.Errorf("expected valid GPU IDs %q, got %v", valid, err)
		}
	}
	for _, invalid := range []string{"gpu0", "0;rm", "0,,1", "-1"} {
		if err := ValidateGPUIDs(invalid); err == nil {
			t.Errorf("expected error for GPU IDs %q", invalid)
		}
	}
}

func TestStaleTextViewLoadedMsgIgnored(t *testing.T) {
	b := NewBackend("/tmp/fake-root")
	b.Exec = &fakeExecutor{}
	m := newInitialModel(b)
	m.activeView = viewLogs
	m.logTab = 1
	m.logsText = "current-tab-1"

	updated, _ := m.Update(textViewLoadedMsg{target: viewLogs, tab: 0, text: "stale-tab-0"})
	um := updated.(model)
	if um.logsText != "current-tab-1" {
		t.Fatalf("stale tab message overwrote logsText: got %q", um.logsText)
	}

	m.activeView = viewMonitor
	m.monitorGPU = true
	m.monitorText = "gpu-view"
	updated, _ = m.Update(textViewLoadedMsg{target: viewMonitor, monitorGPU: false, text: "stale-cpu-view"})
	um = updated.(model)
	if um.monitorText != "gpu-view" {
		t.Fatalf("stale monitor message overwrote monitorText: got %q", um.monitorText)
	}
}

func TestCompactHeaderWithLoadingAndLongHostnameFits80x24(t *testing.T) {
	b := NewBackend("/tmp/fake-root")
	b.Exec = &fakeExecutor{}
	m := newInitialModel(b)
	m.width = 80
	m.height = 24
	m.loading = true
	m.hostname = "very-long-gpu-compute-cluster-node-001.internal.example.org"
	m.resizeViewport()
	m.syncViewportContent()

	lines := strings.Split(m.View(), "\n")
	if len(lines) > 24 {
		t.Fatalf("expected <= 24 lines, got %d", len(lines))
	}
	for i, ln := range lines {
		if w := lipgloss.Width(ln); w > 80 {
			t.Fatalf("line %d overflowed 80 cols: got %d", i, w)
		}
	}
}

func TestViewportNaNPercentAndUsersRowNotMutated(t *testing.T) {
	b := NewBackend("/tmp/fake-root")
	b.Exec = &fakeExecutor{}
	m := newInitialModel(b)
	m.width = 120
	m.height = 30
	m.activeView = viewDashboard
	m.users = []ManagedUser{
		{Username: "alice", UID: "1001", Status: "active", Home: "/mnt/data01/alice", Shell: "/bin/bash", Groups: "users"},
	}
	// Render dashboard first so sidebar renders navActiveStyle with Width(19)
	_ = m.View()

	// Now switch to users and ensure selected row does not wrap to 19 chars
	m.activeView = viewUsers
	m.resizeViewport()
	renderedUsers := stripANSI(m.View())
	if !strings.Contains(renderedUsers, "▸ alice") || strings.Contains(renderedUsers, "▸ alice\n") {
		t.Fatalf("expected active user row on single line, got:\n%s", renderedUsers)
	}

	// Trigger viewport.Height + 1 lines edge case where bubbles ScrollPercent() returns NaN
	m.activeView = viewSMB
	m.resizeViewport()
	m.smbText = strings.Repeat("line\n", m.viewport.Height)
	m.syncViewportContent()
	renderedSMB := stripANSI(m.View())
	if strings.Contains(renderedSMB, "-9223372036854775808") || strings.Contains(renderedSMB, "NaN") {
		t.Fatalf("viewport percentage overflowed on NaN:\n%s", renderedSMB)
	}
}
