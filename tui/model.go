package main

import (
	"strings"
	"sync"
	"time"

	"github.com/charmbracelet/bubbles/spinner"
	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/bubbles/viewport"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/mattn/go-runewidth"
)

type viewID int

const (
	viewDashboard viewID = iota
	viewUsers
	viewBackup
	viewSSH
	viewSMB
	viewMonitor
	viewLogs
	viewActions
	viewReports
)

var navLabels = []string{
	"1 概览仪表盘",
	"2 用户管理",
	"3 备份与压缩",
	"4 SSH 防爆破",
	"5 存储与 SMB",
	"6 监控与 GPU",
	"7 审计与高危",
	"8 运维与定时",
	"9 报告与作业",
}

var navCompactLabels = []string{
	"1概览",
	"2用户",
	"3备份",
	"4SSH",
	"5存储",
	"6GPU",
	"7审计",
	"8运维",
	"9报告",
}

type modalKind int

const (
	modalNone modalKind = iota
	modalFilterUsers
	modalCreateUser
	modalSetPassword
	modalSetQuota
	modalSetResource
	modalDisableUser
	modalConfirmDelete
	modalBackupUser
	modalSSHRecordFailure
	modalSSHCheckIP
	modalSSHPolicy
	modalSSHUnbanIP
	modalApplyGPU
)

type tickMsg time.Time

type dashboardLoadedMsg struct {
	doctor      DoctorReport
	doctorRaw   string
	doctorErr   string
	users       []ManagedUser
	sshSnap     SSHSnapshot
	procMetrics ProcMetrics
}

type userDetailMsg struct {
	username string
	detail   string
	quota    string
	resource string
	backup   string
}

type backupLoadedMsg struct {
	list  string
	sched string
}

type textViewLoadedMsg struct {
	target     viewID
	tab        int
	monitorGPU bool
	riskFilter int
	text       string
}

type actionDoneMsg struct {
	summary string
	err     error
}

type classicExecDoneMsg struct {
	err error
}

type model struct {
	jumpOpen                 bool
	jumpQuery                string
	jumpCursor, readerOffset int
	backend                  *Backend
	hostname                 string

	width  int
	height int

	activeView     viewID
	loading        bool
	monitorLoading bool
	showHelp       bool
	spinner        spinner.Model

	toast    string
	toastErr bool

	// Dashboard & shared state
	doctor      DoctorReport
	doctorRaw   string
	doctorErr   string
	procMetrics ProcMetrics

	// Users view
	users        []ManagedUser
	userFilter   string
	userCursor   int
	userInfo     string
	userQuota    string
	userResource string

	// Backup view
	backupFormats    []string
	backupFmtIdx     int
	backupList       string
	backupSched      string
	backupUserDetail string

	// SSH Guard view
	sshSnap SSHSnapshot

	// Viewport views (SMB / Monitor / Logs / Actions)
	smbText     string
	monitorText string
	logsText    string
	actionsText string
	reportText  string
	logTab      int
	reportTab   int
	riskFilter  int
	opsTab      int
	monitorGPU  bool
	autoMonitor bool
	viewport    viewport.Model

	// Modal prompt state
	modal        modalKind
	modalTitle   string
	modalHint    string
	revealSecret bool
	modalErr     string
	inputs       []textinput.Model
	inputFocus   int
	modalTarget  string
}

func newInitialModel(b *Backend) model {
	sp := spinner.New()
	sp.Spinner = spinner.Dot
	sp.Style = lipgloss.NewStyle().Foreground(palette.accent)

	host := b.Hostname()
	vp := viewport.New(80, 20)
	return model{
		backend:       b,
		hostname:      nonEmpty(host, "localhost"),
		width:         110,
		height:        34,
		activeView:    viewDashboard,
		loading:       true,
		spinner:       sp,
		backupFormats: []string{"zstd", "squashfs", "cram", "xz", "rsync"},
		viewport:      vp,
		autoMonitor:   true,
		procMetrics:   readProcMetrics(),
	}
}

func (m model) Init() tea.Cmd {
	return tea.Batch(
		m.spinner.Tick,
		m.loadDashboardCmd(),
		m.tickCmd(),
	)
}

func (m model) tickCmd() tea.Cmd {
	return tea.Tick(5*time.Second, func(t time.Time) tea.Msg {
		return tickMsg(t)
	})
}

func (m model) loadDashboardCmd() tea.Cmd {
	return func() tea.Msg {
		var (
			rep     DoctorReport
			raw     string
			err     error
			users   []ManagedUser
			sshSnap SSHSnapshot
			wg      sync.WaitGroup
		)
		wg.Add(3)
		go func() {
			defer wg.Done()
			rep, raw, err = m.backend.LoadDoctor()
		}()
		go func() {
			defer wg.Done()
			users, _ = m.backend.LoadUsers()
		}()
		go func() {
			defer wg.Done()
			sshSnap = m.backend.LoadSSHSnapshot()
		}()
		wg.Wait()

		errStr := ""
		if err != nil && raw == "" && len(rep.Checks) == 0 {
			errStr = err.Error()
		}
		return dashboardLoadedMsg{
			doctor:      rep,
			doctorRaw:   raw,
			doctorErr:   errStr,
			users:       users,
			sshSnap:     sshSnap,
			procMetrics: readProcMetrics(),
		}
	}
}

func (m model) loadUserDetailCmd(username string) tea.Cmd {
	return func() tea.Msg {
		var (
			detail, quota, resource, backup string
			wg                              sync.WaitGroup
		)
		wg.Add(4)
		go func() {
			defer wg.Done()
			detail = m.backend.LoadUserInfo(username)
		}()
		go func() {
			defer wg.Done()
			quota = m.backend.LoadUserQuota(username)
		}()
		go func() {
			defer wg.Done()
			resource = m.backend.LoadUserResource(username)
		}()
		go func() {
			defer wg.Done()
			backup = m.backend.LoadBackupUserStatus(username)
		}()
		wg.Wait()
		return userDetailMsg{
			username: username,
			detail:   detail,
			quota:    quota,
			resource: resource,
			backup:   backup,
		}
	}
}

func (m model) loadBackupCmd() tea.Cmd {
	return func() tea.Msg {
		return backupLoadedMsg{
			list:  m.backend.LoadBackupList(),
			sched: m.backend.LoadBackupSchedules(),
		}
	}
}

func (m model) loadTextViewCmd(target viewID, logTab int) tea.Cmd {
	monitorGPU := m.monitorGPU
	return func() tea.Msg {
		var txt string
		switch target {
		case viewSMB:
			txt = m.backend.LoadSMBStatus()
		case viewMonitor:
			if monitorGPU {
				txt = m.backend.LoadGPUStatus()
			} else {
				pm := readProcMetrics()
				txt = pm.Summary + "\n\n" + m.backend.LoadOverview()
			}
		case viewLogs:
			if logTab == 4 {
				txt = m.backend.LoadHighRisk(riskFilterName(m.riskFilter))
			} else {
				txt = m.backend.LoadLogs(logTab)
			}
		case viewActions:
			txt = m.backend.LoadOpsTab(logTab)
		case viewReports:
			txt = m.backend.LoadReport(logTab)
		}
		return textViewLoadedMsg{target: target, tab: logTab, monitorGPU: monitorGPU, riskFilter: m.riskFilter, text: txt}
	}
}

func (m model) filteredUsers() []ManagedUser {
	q := strings.ToLower(strings.TrimSpace(m.userFilter))
	if q == "" {
		return m.users
	}
	var res []ManagedUser
	for _, u := range m.users {
		if strings.Contains(strings.ToLower(u.Username), q) ||
			strings.Contains(strings.ToLower(u.Home), q) ||
			strings.Contains(strings.ToLower(u.Status), q) ||
			strings.Contains(strings.ToLower(u.Groups), q) {
			res = append(res, u)
		}
	}
	return res
}

func (m model) selectedUser() (ManagedUser, bool) {
	list := m.filteredUsers()
	if len(list) == 0 || m.userCursor < 0 || m.userCursor >= len(list) {
		return ManagedUser{}, false
	}
	return list[m.userCursor], true
}

func (m *model) clampUserCursor() {
	list := m.filteredUsers()
	if len(list) == 0 {
		m.userCursor = 0
		return
	}
	if m.userCursor >= len(list) {
		m.userCursor = len(list) - 1
	}
	if m.userCursor < 0 {
		m.userCursor = 0
	}
}

func (m *model) resizeViewport() {
	cw := m.contentWidth()
	ch := m.contentHeight()
	m.viewport.Width = max(36, cw-4)
	// panelStyle border(2) + title/tabs(1) + divider(1) = 4 lines
	m.viewport.Height = max(4, ch-4)
}

func (m *model) syncViewportContent() {
	switch m.activeView {
	case viewSMB:
		m.viewport.SetContent(cleanAndColorizeOutput(nonEmpty(m.smbText, "加载 SMB 状态中...")))
	case viewMonitor:
		m.viewport.SetContent(cleanAndColorizeOutput(nonEmpty(m.monitorText, "加载系统监控中...")))
	case viewLogs:
		m.viewport.SetContent(cleanAndColorizeOutput(nonEmpty(m.logsText, "加载审计日志中...")))
	case viewActions:
		m.viewport.SetContent(cleanAndColorizeOutput(nonEmpty(m.actionsText, "加载动作清单中...")))
	case viewReports:
		m.viewport.SetContent(cleanAndColorizeOutput(nonEmpty(m.reportText, "正在生成运维报告...")))
	}
}

func (m *model) clearModalSecrets() {
	for i := range m.inputs {
		if m.inputs[i].EchoMode == textinput.EchoPassword {
			m.inputs[i].SetValue("")
		}
	}
}

func (m model) openModal(kind modalKind, title, hint, target string, prompts ...modalFieldSpec) model {
	m.modal = kind
	m.modalTitle = title
	m.modalHint = hint
	m.modalErr = ""
	m.revealSecret = false
	m.modalTarget = target
	m.inputFocus = 0
	m.inputs = make([]textinput.Model, len(prompts))
	for i, spec := range prompts {
		ti := textinput.New()
		ti.Placeholder = spec.placeholder
		ti.SetValue(spec.initial)
		ti.Prompt = spec.label + ": "
		ti.CharLimit = 128
		boxW := min(68, max(44, m.width-10))
		maxFieldW := max(14, boxW-8-runewidth.StringWidth(ti.Prompt))
		ti.Width = min(38, maxFieldW)
		if spec.secret {
			ti.CharLimit = 0 // Never silently truncate a pasted password.
			ti.EchoMode = textinput.EchoPassword
			ti.EchoCharacter = '*'
		}
		if i == 0 {
			ti.Focus()
		}
		m.inputs[i] = ti
	}
	return m
}

type modalFieldSpec struct {
	label       string
	placeholder string
	initial     string
	secret      bool
}
