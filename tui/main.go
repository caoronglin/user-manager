package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/spinner"
	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/bubbles/viewport"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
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
)

var navLabels = []string{
	"1 概览仪表盘",
	"2 用户管理",
	"3 备份与压缩",
	"4 SSH 防爆破",
	"5 SMB 与存储",
	"6 系统监控",
	"7 审计与日志",
	"8 动作与经典CLI",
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
	modalSSHUnbanIP
)

type tickMsg time.Time

type dashboardLoadedMsg struct {
	doctor    DoctorReport
	doctorRaw string
	doctorErr string
	users     []ManagedUser
	sshSnap   SSHSnapshot
	proc      string
}

type userDetailMsg struct {
	username string
	detail   string
	backup   string
}

type backupLoadedMsg struct {
	list  string
	sched string
}

type textViewLoadedMsg struct {
	target viewID
	text   string
}

type actionDoneMsg struct {
	summary string
	err     error
}

type classicExecDoneMsg struct {
	err error
}

type model struct {
	backend *Backend

	width  int
	height int

	activeView viewID
	loading    bool
	spinner    spinner.Model

	toast    string
	toastErr bool

	// Dashboard & shared state
	doctor      DoctorReport
	doctorRaw   string
	doctorErr   string
	procSummary string

	// Users view
	users      []ManagedUser
	userFilter string
	userCursor int
	userInfo   string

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
	logTab      int
	autoMonitor bool
	viewport    viewport.Model

	// Modal prompt state
	modal       modalKind
	modalTitle  string
	modalHint   string
	inputs      []textinput.Model
	inputFocus  int
	modalTarget string
}

func newInitialModel(b *Backend) model {
	sp := spinner.New()
	sp.Spinner = spinner.Dot
	sp.Style = lipgloss.NewStyle().Foreground(palette.accent)

	vp := viewport.New(80, 20)
	return model{
		backend:       b,
		width:         110,
		height:        34,
		activeView:    viewDashboard,
		loading:       true,
		spinner:       sp,
		backupFormats: []string{"zstd", "squashfs", "cram", "xz", "rsync"},
		viewport:      vp,
		autoMonitor:   true,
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
		rep, raw, err := m.backend.LoadDoctor()
		errStr := ""
		if err != nil && raw == "" && len(rep.Checks) == 0 {
			errStr = err.Error()
		}
		users, _ := m.backend.LoadUsers()
		sshSnap := m.backend.LoadSSHSnapshot()
		return dashboardLoadedMsg{
			doctor:    rep,
			doctorRaw: raw,
			doctorErr: errStr,
			users:     users,
			sshSnap:   sshSnap,
			proc:      readProcSummary(),
		}
	}
}

func (m model) loadUserDetailCmd(username string) tea.Cmd {
	return func() tea.Msg {
		return userDetailMsg{
			username: username,
			detail:   m.backend.LoadUserInfo(username),
			backup:   m.backend.LoadBackupUserStatus(username),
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
	return func() tea.Msg {
		var txt string
		switch target {
		case viewSMB:
			txt = m.backend.LoadSMBStatus()
		case viewMonitor:
			txt = readProcSummary() + "\n\n" + m.backend.LoadOverview()
		case viewLogs:
			txt = m.backend.LoadLogs(logTab)
		case viewActions:
			txt = m.backend.LoadActions()
		}
		return textViewLoadedMsg{target: target, text: txt}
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
			strings.Contains(strings.ToLower(u.Status), q) {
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
	m.viewport.Width = max(40, cw-4)
	m.viewport.Height = max(6, ch-5)
}

func (m *model) syncViewportContent() {
	switch m.activeView {
	case viewSMB:
		m.viewport.SetContent(nonEmpty(m.smbText, "加载 SMB 状态中..."))
	case viewMonitor:
		m.viewport.SetContent(nonEmpty(m.monitorText, "加载系统监控中..."))
	case viewLogs:
		m.viewport.SetContent(nonEmpty(m.logsText, "加载审计日志中..."))
	case viewActions:
		m.viewport.SetContent(nonEmpty(m.actionsText, "加载动作清单中..."))
	}
}

func (m model) openModal(kind modalKind, title, hint, target string, prompts ...modalFieldSpec) model {
	m.modal = kind
	m.modalTitle = title
	m.modalHint = hint
	m.modalTarget = target
	m.inputFocus = 0
	m.inputs = make([]textinput.Model, len(prompts))
	for i, spec := range prompts {
		ti := textinput.New()
		ti.Placeholder = spec.placeholder
		ti.SetValue(spec.initial)
		ti.Prompt = spec.label + ": "
		ti.CharLimit = 128
		ti.Width = 42
		if spec.secret {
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

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		m.resizeViewport()
		return m, nil

	case spinner.TickMsg:
		if m.loading {
			var cmd tea.Cmd
			m.spinner, cmd = m.spinner.Update(msg)
			return m, cmd
		}
		return m, nil

	case tickMsg:
		cmds := []tea.Cmd{m.tickCmd()}
		m.procSummary = readProcSummary()
		if m.activeView == viewMonitor && m.autoMonitor && m.modal == modalNone {
			cmds = append(cmds, m.loadTextViewCmd(viewMonitor, m.logTab))
		}
		return m, tea.Batch(cmds...)

	case dashboardLoadedMsg:
		m.loading = false
		m.doctor = msg.doctor
		m.doctorRaw = msg.doctorRaw
		m.doctorErr = msg.doctorErr
		m.users = msg.users
		m.sshSnap = msg.sshSnap
		m.procSummary = msg.proc
		m.clampUserCursor()
		if u, ok := m.selectedUser(); ok {
			return m, m.loadUserDetailCmd(u.Username)
		}
		return m, nil

	case userDetailMsg:
		if u, ok := m.selectedUser(); ok && u.Username == msg.username {
			m.userInfo = msg.detail
			m.backupUserDetail = msg.backup
		}
		return m, nil

	case backupLoadedMsg:
		m.loading = false
		m.backupList = msg.list
		m.backupSched = msg.sched
		return m, nil

	case textViewLoadedMsg:
		m.loading = false
		switch msg.target {
		case viewSMB:
			m.smbText = msg.text
		case viewMonitor:
			m.monitorText = msg.text
		case viewLogs:
			m.logsText = msg.text
		case viewActions:
			m.actionsText = msg.text
		}
		if m.activeView == msg.target {
			m.syncViewportContent()
			m.viewport.GotoTop()
		}
		return m, nil

	case actionDoneMsg:
		m.loading = false
		m.toast = msg.summary
		m.toastErr = msg.err != nil
		cmds := []tea.Cmd{m.loadDashboardCmd()}
		if m.activeView == viewBackup {
			cmds = append(cmds, m.loadBackupCmd())
		} else if m.activeView == viewSMB || m.activeView == viewLogs || m.activeView == viewMonitor {
			cmds = append(cmds, m.loadTextViewCmd(m.activeView, m.logTab))
		}
		return m, tea.Batch(cmds...)

	case classicExecDoneMsg:
		if msg.err != nil {
			m.toast = "经典 CLI 返回: " + msg.err.Error()
			m.toastErr = true
		} else {
			m.toast = "已从经典终端返回 Bubble Tea TUI"
			m.toastErr = false
		}
		return m, m.loadDashboardCmd()

	case tea.KeyMsg:
		if m.modal != modalNone {
			return m.updateModal(msg)
		}
		return m.updateMainKey(msg)
	}
	return m, nil
}

func (m model) updateModal(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch msg.String() {
	case "esc":
		m.modal = modalNone
		return m, nil
	case "tab", "down":
		if len(m.inputs) > 1 {
			m.inputs[m.inputFocus].Blur()
			m.inputFocus = (m.inputFocus + 1) % len(m.inputs)
			m.inputs[m.inputFocus].Focus()
		}
		return m, nil
	case "shift+tab", "up":
		if len(m.inputs) > 1 {
			m.inputs[m.inputFocus].Blur()
			m.inputFocus = (m.inputFocus - 1 + len(m.inputs)) % len(m.inputs)
			m.inputs[m.inputFocus].Focus()
		}
		return m, nil
	case "enter":
		if m.inputFocus < len(m.inputs)-1 {
			m.inputs[m.inputFocus].Blur()
			m.inputFocus++
			m.inputs[m.inputFocus].Focus()
			return m, nil
		}
		return m.submitModal()
	}

	if m.inputFocus >= 0 && m.inputFocus < len(m.inputs) {
		var cmd tea.Cmd
		m.inputs[m.inputFocus], cmd = m.inputs[m.inputFocus].Update(msg)
		return m, cmd
	}
	return m, nil
}

func (m model) submitModal() (tea.Model, tea.Cmd) {
	kind := m.modal
	target := m.modalTarget
	vals := make([]string, len(m.inputs))
	for i, in := range m.inputs {
		vals[i] = strings.TrimSpace(in.Value())
	}
	m.modal = modalNone

	switch kind {
	case modalFilterUsers:
		m.userFilter = vals[0]
		m.clampUserCursor()
		if u, ok := m.selectedUser(); ok {
			return m, m.loadUserDetailCmd(u.Username)
		}
		return m, nil

	case modalCreateUser:
		if vals[0] == "" || vals[1] == "" || vals[2] == "" {
			m.toast = "创建失败: 用户名、密码和主目录不能为空"
			m.toastErr = true
			return m, nil
		}
		miniforge := strings.EqualFold(vals[3], "y") || strings.EqualFold(vals[3], "yes") || vals[3] == "1"
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserCreate(vals[0], vals[1], vals[2], miniforge)
			return actionDoneMsg{summary: nonEmpty(out, "已提交创建用户 "+vals[0]), err: err}
		})

	case modalSetPassword:
		if vals[0] == "" {
			m.toast = "密码不能为空"
			m.toastErr = true
			return m, nil
		}
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserSetPassword(target, vals[0])
			return actionDoneMsg{summary: nonEmpty(out, "密码已更新"), err: err}
		})

	case modalSetQuota:
		if vals[0] == "" {
			return m, nil
		}
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserSetQuota(target, vals[0])
			return actionDoneMsg{summary: nonEmpty(out, "配额已更新"), err: err}
		})

	case modalSetResource:
		if vals[0] == "" || vals[1] == "" {
			return m, nil
		}
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserSetResource(target, vals[0], vals[1])
			return actionDoneMsg{summary: nonEmpty(out, "资源限制已更新"), err: err}
		})

	case modalDisableUser:
		reason := nonEmpty(vals[0], "管理员停用")
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserDisable(target, reason)
			return actionDoneMsg{summary: nonEmpty(out, "已停用账户 "+target), err: err}
		})

	case modalConfirmDelete:
		if vals[0] != target {
			m.toast = "确认用户名不匹配，已取消删除"
			m.toastErr = true
			return m, nil
		}
		backupFirst := !strings.EqualFold(vals[1], "n")
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserDelete(target, backupFirst)
			return actionDoneMsg{summary: nonEmpty(out, "已删除用户 "+target), err: err}
		})

	case modalBackupUser:
		uname := vals[0]
		if uname == "" {
			return m, nil
		}
		fmtName := m.backupFormats[m.backupFmtIdx]
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.RunBackup(uname, fmtName)
			return actionDoneMsg{summary: nonEmpty(out, fmt.Sprintf("已完成 %s (%s) 备份", uname, fmtName)), err: err}
		})

	case modalSSHRecordFailure:
		ip := vals[0]
		if ip == "" {
			return m, nil
		}
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.SSHRecordFailure(ip)
			return actionDoneMsg{summary: out, err: err}
		})

	case modalSSHCheckIP:
		ip := vals[0]
		if ip == "" {
			return m, nil
		}
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.SSHCheckIP(ip)
			return actionDoneMsg{summary: out, err: err}
		})

	case modalSSHUnbanIP:
		ip := vals[0]
		if ip == "" {
			return m, nil
		}
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.SSHUnbanIP(ip)
			return actionDoneMsg{summary: nonEmpty(out, "已解除封禁 "+ip), err: err}
		})
	}
	return m, nil
}

func (m model) switchView(v viewID) (model, tea.Cmd) {
	m.activeView = v
	m.resizeViewport()
	m.syncViewportContent()
	switch v {
	case viewDashboard:
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, m.loadDashboardCmd())
	case viewUsers:
		if u, ok := m.selectedUser(); ok {
			return m, m.loadUserDetailCmd(u.Username)
		}
	case viewBackup:
		m.loading = true
		cmds := []tea.Cmd{m.spinner.Tick, m.loadBackupCmd()}
		if u, ok := m.selectedUser(); ok {
			cmds = append(cmds, m.loadUserDetailCmd(u.Username))
		}
		return m, tea.Batch(cmds...)
	case viewSSH:
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, m.loadDashboardCmd())
	case viewSMB, viewMonitor, viewLogs, viewActions:
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(v, m.logTab))
	}
	return m, nil
}

func (m model) updateMainKey(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	key := msg.String()
	switch key {
	case "ctrl+c", "Q":
		return m, tea.Quit
	case "1", "2", "3", "4", "5", "6", "7", "8":
		idx := int(key[0] - '1')
		return m.switchView(viewID(idx))
	case "tab":
		next := (int(m.activeView) + 1) % len(navLabels)
		return m.switchView(viewID(next))
	case "shift+tab":
		prev := (int(m.activeView) - 1 + len(navLabels)) % len(navLabels)
		return m.switchView(viewID(prev))
	case "r":
		return m.switchView(m.activeView)
	case "c":
		cmd := exec.Command("bash", m.backend.ScriptPath("user_manager.sh"))
		cmd.Dir = m.backend.Root
		return m, tea.ExecProcess(cmd, func(err error) tea.Msg {
			return classicExecDoneMsg{err: err}
		})
	}

	// View-specific bindings
	switch m.activeView {
	case viewDashboard:
		switch key {
		case "q":
			return m, tea.Quit
		case "n":
			return m.openModal(modalCreateUser, "新建托管用户", "输入用户名、密码、主目录路径与是否安装 Miniforge(y/n)", "",
				modalFieldSpec{label: "用户名", placeholder: "alice"},
				modalFieldSpec{label: "密码", placeholder: "至少8位强密码", secret: true},
				modalFieldSpec{label: "主目录", placeholder: "/mnt/data1/alice", initial: "/home/"},
				modalFieldSpec{label: "Miniforge(y/n)", initial: "n"},
			), nil
		case "b":
			def := ""
			if u, ok := m.selectedUser(); ok {
				def = u.Username
			}
			return m.openModal(modalBackupUser, "执行高压缩备份 ("+m.backupFormats[m.backupFmtIdx]+")", "输入要备份的用户名", "",
				modalFieldSpec{label: "用户名", initial: def, placeholder: "alice"},
			), nil
		case "s":
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
				out, err := m.backend.SSHConfigurePolicy()
				return actionDoneMsg{summary: nonEmpty(out, "已配置 SSH 登录前警告与 3 次失败封禁 5 分钟策略"), err: err}
			})
		}

	case viewUsers:
		switch key {
		case "q":
			return m.switchView(viewDashboard)
		case "up", "k":
			if m.userCursor > 0 {
				m.userCursor--
				if u, ok := m.selectedUser(); ok {
					return m, m.loadUserDetailCmd(u.Username)
				}
			}
		case "down", "j":
			list := m.filteredUsers()
			if m.userCursor < len(list)-1 {
				m.userCursor++
				if u, ok := m.selectedUser(); ok {
					return m, m.loadUserDetailCmd(u.Username)
				}
			}
		case "/":
			return m.openModal(modalFilterUsers, "搜索过滤用户", "留空回车可清除筛选", "",
				modalFieldSpec{label: "关键词", initial: m.userFilter, placeholder: "用户名 / 路径 / active"},
			), nil
		case "n":
			return m.openModal(modalCreateUser, "新建托管用户", "输入用户名、密码、主目录路径与是否安装 Miniforge(y/n)", "",
				modalFieldSpec{label: "用户名", placeholder: "alice"},
				modalFieldSpec{label: "密码", placeholder: "至少8位强密码", secret: true},
				modalFieldSpec{label: "主目录", placeholder: "/mnt/data1/alice", initial: "/home/"},
				modalFieldSpec{label: "Miniforge(y/n)", initial: "n"},
			), nil
		case "p":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalSetPassword, "修改用户密码 — "+u.Username, "将同步修改 Linux 与 SMB 密码", u.Username,
					modalFieldSpec{label: "新密码", placeholder: "输入新密码", secret: true},
				), nil
			}
		case "q_quota", "o":
		case "l":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalSetResource, "设置 CPU/内存限额 — "+u.Username, "例如 50% 与 8G", u.Username,
					modalFieldSpec{label: "CPU配额", initial: "50%"},
					modalFieldSpec{label: "内存限制", initial: "8G"},
				), nil
			}
		case "x":
			if u, ok := m.selectedUser(); ok {
				if u.Status == "disabled" {
					m.loading = true
					uname := u.Username
					return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
						out, err := m.backend.UserEnable(uname)
						return actionDoneMsg{summary: nonEmpty(out, "已恢复账号 "+uname), err: err}
					})
				}
				return m.openModal(modalDisableUser, "停用/挂起账号 — "+u.Username, "锁定登录、设为 nologin 并禁用 SMB", u.Username,
					modalFieldSpec{label: "停用原因", initial: "管理员临时停用"},
				), nil
			}
		case "b":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalBackupUser, "备份用户 "+u.Username+" ("+m.backupFormats[m.backupFmtIdx]+")", "确认执行高压缩备份", "",
					modalFieldSpec{label: "用户名", initial: u.Username},
				), nil
			}
		case "D", "delete":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalConfirmDelete, "危险操作: 删除用户 — "+u.Username, "请输入精确用户名确认删除", u.Username,
					modalFieldSpec{label: "确认用户名", placeholder: u.Username},
					modalFieldSpec{label: "先备份(y/n)", initial: "y"},
				), nil
			}
		}
		if key == "g" || key == "Q_quota" || key == "u" {
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalSetQuota, "调整磁盘配额 — "+u.Username, "如 500G / 1T", u.Username,
					modalFieldSpec{label: "新配额", initial: "500G"},
				), nil
			}
		}

	case viewBackup:
		switch key {
		case "q":
			return m.switchView(viewDashboard)
		case "f":
			m.backupFmtIdx = (m.backupFmtIdx + 1) % len(m.backupFormats)
			m.toast = "已切换备份归档格式为: " + m.backupFormats[m.backupFmtIdx]
			m.toastErr = false
		case "b":
			def := ""
			if u, ok := m.selectedUser(); ok {
				def = u.Username
			}
			return m.openModal(modalBackupUser, "执行高压缩备份 ("+m.backupFormats[m.backupFmtIdx]+")", "支持 zstd / squashfs / cram / xz / rsync", "",
				modalFieldSpec{label: "用户名", initial: def, placeholder: "alice"},
			), nil
		case "v":
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
				out, err := m.backend.VerifyBackups("")
				return actionDoneMsg{summary: nonEmpty(out, "SHA256 完整性验证完成"), err: err}
			})
		}

	case viewSSH:
		switch key {
		case "q":
			return m.switchView(viewDashboard)
		case "p":
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
				out, err := m.backend.SSHConfigurePolicy()
				return actionDoneMsg{summary: nonEmpty(out, "已部署 SSH 登录前警告 Banner 与 3次失败封禁5分钟策略"), err: err}
			})
		case "t":
			return m.openModal(modalSSHRecordFailure, "记录/测试 SSH 失败次数", "同一IP连续失败3次将返回: 已失败3次，该IP将被封禁5分钟", "",
				modalFieldSpec{label: "源 IP 地址", placeholder: "192.168.1.50"},
			), nil
		case "k":
			return m.openModal(modalSSHCheckIP, "检查 IP 封禁状态", "查询指定 IP 是否处于 5 分钟封禁期", "",
				modalFieldSpec{label: "源 IP 地址", placeholder: "192.168.1.50"},
			), nil
		case "u":
			return m.openModal(modalSSHUnbanIP, "解除 IP 封禁", "重置失败计数并调用 fail2ban 解封", "",
				modalFieldSpec{label: "目标 IP 地址", placeholder: "192.168.1.50"},
			), nil
		}

	case viewMonitor:
		if key == "q" {
			return m.switchView(viewDashboard)
		}
		if key == "t" {
			m.autoMonitor = !m.autoMonitor
			m.toast = fmt.Sprintf("监控自动刷新(5s): %v", m.autoMonitor)
			m.toastErr = false
			return m, nil
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd

	case viewLogs:
		switch key {
		case "q":
			return m.switchView(viewDashboard)
		case "f1", "a":
			m.logTab = 0
			return m, m.loadTextViewCmd(viewLogs, m.logTab)
		case "f2", "s":
			m.logTab = 1
			return m, m.loadTextViewCmd(viewLogs, m.logTab)
		case "f3":
			m.logTab = 2
			return m, m.loadTextViewCmd(viewLogs, m.logTab)
		case "f4":
			m.logTab = 3
			return m, m.loadTextViewCmd(viewLogs, m.logTab)
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd

	case viewSMB, viewActions:
		if key == "q" {
			return m.switchView(viewDashboard)
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd
	}

	return m, nil
}

func (m model) contentWidth() int {
	if m.width >= 98 {
		return max(40, m.width-25)
	}
	return max(40, m.width-2)
}

func (m model) contentHeight() int {
	topH := 3
	if m.width < 98 {
		topH = 5
	}
	return max(10, m.height-topH-4)
}

func (m model) View() string {
	host, _ := os.Hostname()
	headerLeft := badgeStyle.Render("USER-MANAGER · BUBBLE TEA TUI") + "  " +
		titleStyle.Render(navLabels[int(m.activeView)])
	headerRight := mutedStyle.Render("主机: " + nonEmpty(host, "localhost") + "   |   " + time.Now().Format("15:04:05"))
	if m.loading {
		headerRight = m.spinner.View() + " 刷新中…   " + headerRight
	}

	gap := max(2, m.width-lipgloss.Width(headerLeft)-lipgloss.Width(headerRight)-4)
	header := headerStyle.Width(max(40, m.width-2)).Render(headerLeft + strings.Repeat(" ", gap) + headerRight)

	cw := m.contentWidth()
	ch := m.contentHeight()

	var bodyContent string
	switch m.activeView {
	case viewDashboard:
		bodyContent = m.renderDashboardView(cw, ch)
	case viewUsers:
		bodyContent = m.renderUsersView(cw, ch)
	case viewBackup:
		bodyContent = m.renderBackupView(cw, ch)
	case viewSSH:
		bodyContent = m.renderSSHView(cw, ch)
	case viewSMB:
		bodyContent = m.renderViewportView("SMB 共享与账号管理", m.viewport.View(), cw, ch, "↑/↓ 滚动  r 刷新")
	case viewMonitor:
		autoLabel := "自动刷新:开(t)"
		if !m.autoMonitor {
			autoLabel = "自动刷新:关(t)"
		}
		bodyContent = m.renderViewportView("系统实时监控与硬件概览", m.viewport.View(), cw, ch, autoLabel+"  r 手动刷新")
	case viewLogs:
		tabHint := "[a] 审计日志  [s] SSH认证失败  [r] 刷新  ↑/↓ 滚动"
		bodyContent = m.renderViewportView("审计与运维日志", m.viewport.View(), cw, ch, tabHint)
	case viewActions:
		bodyContent = m.renderViewportView("已注册运维动作与经典交互入口", m.viewport.View(), cw, ch, "按 [c] 随时进入经典菜单向导  ↑/↓ 滚动")
	}

	var mainArea string
	if m.width >= 98 {
		var side strings.Builder
		side.WriteString(sectionTitleStyle.Render("导航视图") + "\n\n")
		for i, lbl := range navLabels {
			if viewID(i) == m.activeView {
				side.WriteString(navActiveStyle.Width(19).Render(lbl) + "\n")
			} else {
				side.WriteString(navItemStyle.Width(19).Render(lbl) + "\n")
			}
		}
		side.WriteString("\n" + mutedStyle.Render("Tab / 1-8 切换") + "\n")
		side.WriteString(mutedStyle.Render("c 经典交互菜单") + "\n")
		side.WriteString(mutedStyle.Render("Q 退出 TUI"))
		sidebar := sidebarStyle.Width(22).Height(max(12, ch-1)).Render(side.String())
		mainArea = lipgloss.JoinHorizontal(lipgloss.Top, sidebar, " ", bodyContent)
	} else {
		var tabs []string
		for i, lbl := range navLabels {
			if viewID(i) == m.activeView {
				tabs = append(tabs, tabActiveStyle.Render(lbl))
			} else {
				tabs = append(tabs, tabItemStyle.Render(lbl))
			}
		}
		tabBar := lipgloss.JoinHorizontal(lipgloss.Left, tabs...)
		mainArea = lipgloss.JoinVertical(lipgloss.Left, tabBar, bodyContent)
	}

	toastBar := ""
	if m.toast != "" {
		if m.toastErr {
			toastBar = "\n" + dangerStyle.Render(" ✖ "+m.toast)
		} else {
			toastBar = "\n" + okStyle.Render(" ✔ "+m.toast)
		}
	}

	footer := footerStyle.Width(max(40, m.width-2)).Render(
		keyHintStyle.Render("1-8") + " 切页  " +
			keyHintStyle.Render("Tab") + " 下一视图  " +
			keyHintStyle.Render("r") + " 刷新  " +
			keyHintStyle.Render("c") + " 经典CLI  " +
			keyHintStyle.Render("Q/Ctrl+C") + " 退出",
	)

	screen := lipgloss.JoinVertical(lipgloss.Left, header, mainArea+toastBar, footer)
	if m.modal != modalNone {
		return m.renderModalOverlay(screen)
	}
	return screen
}

func (m model) renderModalOverlay(bg string) string {
	var b strings.Builder
	b.WriteString(titleStyle.Render(m.modalTitle) + "\n")
	if m.modalHint != "" {
		b.WriteString(mutedStyle.Render(m.modalHint) + "\n")
	}
	b.WriteString("\n")
	for _, in := range m.inputs {
		b.WriteString(in.View() + "\n")
	}
	b.WriteString("\n" + mutedStyle.Render("[Enter] 下一步/确认   [Tab] 切换字段   [Esc] 取消"))
	box := modalStyle.Width(min(72, max(44, m.width-10))).Render(b.String())
	return lipgloss.Place(max(40, m.width), max(20, m.height), lipgloss.Center, lipgloss.Center, box,
		lipgloss.WithWhitespaceChars(" "))
}

func main() {
	root := resolveProjectRoot()
	backend := NewBackend(root)
	m := newInitialModel(backend)
	p := tea.NewProgram(m, tea.WithAltScreen())
	if _, err := p.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "Bubble Tea TUI 启动失败: %v\n", err)
		os.Exit(1)
	}
}
