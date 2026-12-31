package main

import (
	"fmt"
	"strings"

	"github.com/charmbracelet/bubbles/spinner"
	"github.com/charmbracelet/bubbles/textinput"
	tea "github.com/charmbracelet/bubbletea"
)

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
		m.procMetrics = readProcMetrics()
		if m.activeView == viewMonitor && m.autoMonitor && !m.monitorLoading && m.modal == modalNone && !m.showHelp {
			m.monitorLoading = true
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
		m.procMetrics = msg.procMetrics
		m.clampUserCursor()
		if u, ok := m.selectedUser(); ok {
			return m, m.loadUserDetailCmd(u.Username)
		}
		return m, nil

	case userDetailMsg:
		if u, ok := m.selectedUser(); ok && u.Username == msg.username {
			m.userInfo = msg.detail
			m.userQuota = msg.quota
			m.userResource = msg.resource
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
		if msg.target == viewMonitor {
			m.monitorLoading = false
		}
		switch msg.target {
		case viewSMB:
			m.smbText = msg.text
		case viewMonitor:
			if msg.monitorGPU != m.monitorGPU {
				return m, nil
			}
			m.monitorText = msg.text
		case viewLogs:
			if msg.tab != m.logTab || (msg.tab == 4 && msg.riskFilter != m.riskFilter) {
				return m, nil
			}
			m.logsText = msg.text
		case viewActions:
			if msg.tab != m.opsTab {
				return m, nil
			}
			m.actionsText = msg.text
		case viewReports:
			if msg.tab != m.reportTab {
				return m, nil
			}
			m.reportText = msg.text
		}
		if m.activeView == msg.target {
			m.syncViewportContent()
			if msg.target != viewMonitor {
				m.viewport.GotoTop()
			}
		}
		return m, nil

	case actionDoneMsg:
		m.loading = false
		m.toast = firstLine(msg.summary)
		m.toastErr = msg.err != nil
		if msg.err != nil {
			m.toast = "操作失败：" + firstLine(msg.err.Error())
		}
		cmds := []tea.Cmd{m.loadDashboardCmd()}
		if m.activeView == viewBackup {
			cmds = append(cmds, m.loadBackupCmd())
		} else if m.activeView == viewSMB || m.activeView == viewLogs || m.activeView == viewMonitor {
			cmds = append(cmds, m.loadTextViewCmd(m.activeView, m.logTab))
		} else if m.activeView == viewActions {
			cmds = append(cmds, m.loadTextViewCmd(viewActions, m.opsTab))
		} else if m.activeView == viewReports {
			cmds = append(cmds, m.loadTextViewCmd(viewReports, m.reportTab))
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

	case tea.MouseMsg:
		if m.smallTerminal() || m.jumpOpen {
			return m, nil
		}
		return m.handleMouse(msg)

	case tea.KeyMsg:
		if m.smallTerminal() {
			if msg.String() == "ctrl+c" {
				return m, tea.Quit
			}
			return m, nil
		}
		if m.jumpOpen {
			return m.jumpKey(msg)
		}
		if m.showHelp {
			if m.readerMove(msg.String(), m.helpBody()) {
				return m, nil
			}
			switch msg.String() {
			case "esc", "?", "q", "enter":
				m.showHelp = false
			case "ctrl+c":
				return m, tea.Quit
			}
			return m, nil
		}
		if m.modal != modalNone {
			return m.updateModal(msg)
		}
		return m.updateMainKey(msg)
	}
	return m, nil
}

func (m model) updateModal(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch msg.String() {
	case "ctrl+g":
		for i := range m.inputs {
			if m.inputs[i].EchoMode == textinput.EchoPassword {
				password, err := GeneratePassword()
				if err != nil {
					m.modalErr = "安全随机生成失败"
					return m, nil
				}
				m.inputs[i].SetValue(password)
				m.revealSecret = false
				m.modalErr = ""
				return m, nil
			}
		}
		return m, nil
	case "ctrl+e":
		for i := range m.inputs {
			if m.inputs[i].EchoMode == textinput.EchoPassword {
				m.revealSecret = !m.revealSecret
				return m, nil
			}
		}
		return m, nil
	case "ctrl+c":
		m.clearModalSecrets()
		return m, tea.Quit
	case "esc":
		action, target := "", m.modalTarget
		switch m.modal {
		case modalConfirmDelete:
			action = "user.delete"
		case modalSSHPolicy:
			action, target = "ssh.policy", "sshd"
		}
		m.clearModalSecrets()
		m.modal = modalNone
		m.modalErr = ""
		if action != "" && m.backend != nil {
			return m, func() tea.Msg {
				if err := m.backend.AuditCancellation(action, target); err != nil {
					return actionDoneMsg{summary: "已取消；高危审计记录写入失败", err: err}
				}
				return nil
			}
		}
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
		m.modalErr = ""
		return m, cmd
	}
	return m, nil
}

func (m model) submitModal() (tea.Model, tea.Cmd) {
	kind := m.modal
	target := m.modalTarget
	vals := make([]string, len(m.inputs))
	for i, in := range m.inputs {
		if in.EchoMode == textinput.EchoPassword {
			vals[i] = in.Value()
		} else {
			vals[i] = strings.TrimSpace(in.Value())
		}
	}

	switch kind {
	case modalFilterUsers:
		m.modal = modalNone
		m.userFilter = vals[0]
		m.clampUserCursor()
		if u, ok := m.selectedUser(); ok {
			return m, m.loadUserDetailCmd(u.Username)
		}
		return m, nil

	case modalSSHPolicy:
		return m.confirmSSH(vals)
	case modalCreateUser:
		if err := ValidateUsername(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		if err := ValidatePassword(vals[1]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		if err := ValidateHomeDir(vals[2]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		miniforge := strings.EqualFold(vals[3], "y") || strings.EqualFold(vals[3], "yes") || vals[3] == "1"
		uname, pass, home := vals[0], vals[1], vals[2]
		m.clearModalSecrets()
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserCreate(uname, pass, home, miniforge)
			return actionDoneMsg{summary: nonEmpty(out, "已创建用户 "+uname), err: err}
		})

	case modalSetPassword:
		if err := ValidatePassword(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		newPass := vals[0]
		m.clearModalSecrets()
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserSetPassword(target, newPass)
			return actionDoneMsg{summary: nonEmpty(out, "密码已更新"), err: err}
		})

	case modalSetQuota:
		if err := ValidateQuota(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		qVal := vals[0]
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserSetQuota(target, qVal)
			return actionDoneMsg{summary: nonEmpty(out, "配额已更新"), err: err}
		})

	case modalSetResource:
		if err := ValidateCPUQuota(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		if err := ValidateMemoryLimit(vals[1]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		cpuVal, memVal := vals[0], vals[1]
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserSetResource(target, cpuVal, memVal)
			return actionDoneMsg{summary: nonEmpty(out, "资源限制已更新"), err: err}
		})

	case modalDisableUser:
		reason := nonEmpty(vals[0], "管理员停用")
		if err := ValidateReason(reason); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserDisable(target, reason)
			return actionDoneMsg{summary: nonEmpty(out, "已停用账户 "+target), err: err}
		})

	case modalConfirmDelete:
		if vals[0] != target {
			m.modalErr = "确认用户名不匹配，请精确输入 " + target
			return m, nil
		}
		backupFirst := !strings.EqualFold(vals[1], "n")
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.UserDelete(target, backupFirst)
			return actionDoneMsg{summary: nonEmpty(out, "已删除用户 "+target), err: err}
		})

	case modalBackupUser:
		if err := ValidateUsername(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		uname := vals[0]
		fmtName := m.backupFormats[m.backupFmtIdx]
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.RunBackup(uname, fmtName)
			return actionDoneMsg{summary: nonEmpty(out, fmt.Sprintf("已完成 %s (%s) 备份", uname, fmtName)), err: err}
		})

	case modalSSHRecordFailure:
		if err := ValidateIP(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		ip := vals[0]
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.SSHRecordFailure(ip)
			return actionDoneMsg{summary: out, err: err}
		})

	case modalSSHCheckIP:
		if err := ValidateIP(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		ip := vals[0]
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.SSHCheckIP(ip)
			return actionDoneMsg{summary: out, err: err}
		})

	case modalSSHUnbanIP:
		if err := ValidateIP(vals[0]); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		ip := vals[0]
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.SSHUnbanIP(ip)
			return actionDoneMsg{summary: nonEmpty(out, "已解除封禁 "+ip), err: err}
		})

	case modalApplyGPU:
		uname := strings.TrimSpace(vals[0])
		preset := strings.TrimSpace(vals[1])
		gpuIDs := strings.TrimSpace(vals[2])
		if err := ValidateUsername(uname); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		switch preset {
		case "shared", "single-gpu", "multi-gpu", "cpu-only":
		default:
			m.modalErr = "策略须为 shared / single-gpu / multi-gpu / cpu-only"
			return m, nil
		}
		if err := ValidateGPUIDs(gpuIDs); err != nil {
			m.modalErr = err.Error()
			return m, nil
		}
		m.modal = modalNone
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.ApplyGPUPreset(uname, preset, gpuIDs)
			return actionDoneMsg{summary: nonEmpty(out, "已更新 GPU 策略"), err: err}
		})
	}
	m.modal = modalNone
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
	case viewSMB, viewMonitor, viewLogs:
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(v, m.logTab))
	case viewActions:
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
	case viewReports:
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
	}
	return m, nil
}

func (m model) updateMainKey(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	key := msg.String()
	switch key {
	case "ctrl+k":
		m.jumpQuery = ""
		m.jumpCursor = 0
		m.jumpOpen = true
		return m, nil
	case "ctrl+c", "Q":
		return m, tea.Quit
	case "?":
		m.readerOffset = 0
		m.showHelp = true
		return m, nil
	case "1", "2", "3", "4", "5", "6", "7", "8", "9":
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
		return m, m.backend.ClassicMenuTeaCmd(func(err error) tea.Msg {
			return classicExecDoneMsg{err: err}
		})
	}

	// View-specific bindings
	switch m.activeView {
	case viewDashboard:
		switch key {
		case "q":
			return m, tea.Quit
		case "h":
			m.logTab = 2
			return m.switchView(viewLogs)
		case "n":
			return m.openModal(modalCreateUser, "新建托管用户", "密码通过标准输入安全传递，不落入进程命令行", "",
				modalFieldSpec{label: "用户名", placeholder: "Alice_01"},
				modalFieldSpec{label: "密码", placeholder: "非空 / Ctrl+G 随机生成", secret: true},
				modalFieldSpec{label: "主目录", placeholder: "/home/alice"},
				modalFieldSpec{label: "Miniforge(y/n)", initial: "n"},
			), nil
		case "b":
			def := ""
			if u, ok := m.selectedUser(); ok {
				def = u.Username
			}
			return m.openModal(modalBackupUser, "执行高压缩备份 ("+m.backupFormats[m.backupFmtIdx]+")", "输入要备份的用户名", "",
				modalFieldSpec{label: "用户名", initial: def, placeholder: "Alice_01"},
			), nil
		case "s":
			return m.sshPolicyPrompt()
		}

	case viewUsers:
		switch key {
		case "i":
			m.reportTab = 5
			return m.switchView(viewReports)
		case "q", "esc":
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
		case "pgup":
			m.userCursor = max(0, m.userCursor-10)
			if u, ok := m.selectedUser(); ok {
				return m, m.loadUserDetailCmd(u.Username)
			}
		case "pgdown":
			list := m.filteredUsers()
			if len(list) > 0 {
				m.userCursor = min(len(list)-1, m.userCursor+10)
				if u, ok := m.selectedUser(); ok {
					return m, m.loadUserDetailCmd(u.Username)
				}
			}
		case "home":
			m.userCursor = 0
			if u, ok := m.selectedUser(); ok {
				return m, m.loadUserDetailCmd(u.Username)
			}
		case "end":
			list := m.filteredUsers()
			if len(list) > 0 {
				m.userCursor = len(list) - 1
				if u, ok := m.selectedUser(); ok {
					return m, m.loadUserDetailCmd(u.Username)
				}
			}
		case "/":
			return m.openModal(modalFilterUsers, "搜索过滤用户", "按用户名 / 路径 / 状态 / 用户组筛选", "",
				modalFieldSpec{label: "关键词", initial: m.userFilter, placeholder: "alice / active / lab"},
			), nil
		case "n":
			return m.openModal(modalCreateUser, "新建托管用户", "密码通过标准输入安全传递，不落入进程命令行", "",
				modalFieldSpec{label: "用户名", placeholder: "Alice_01"},
				modalFieldSpec{label: "密码", placeholder: "非空 / Ctrl+G 随机生成", secret: true},
				modalFieldSpec{label: "主目录", placeholder: "/home/alice"},
				modalFieldSpec{label: "Miniforge(y/n)", initial: "n"},
			), nil
		case "p":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalSetPassword, "修改用户密码 — "+u.Username, "将同步修改 Linux 与 SMB 密码（通过 stdin 安全传递）", u.Username,
					modalFieldSpec{label: "新密码", placeholder: "非空 / Ctrl+G 随机生成", secret: true},
				), nil
			}
		case "g", "u":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalSetQuota, "调整磁盘配额 — "+u.Username, "格式示例: 500G / 1T / 100M", u.Username,
					modalFieldSpec{label: "新配额", initial: "500G"},
				), nil
			}
		case "l":
			if u, ok := m.selectedUser(); ok {
				return m.openModal(modalSetResource, "设置 CPU/内存限额 — "+u.Username, "systemd cgroup v2 规则，例如 150% 与 8G", u.Username,
					modalFieldSpec{label: "CPU配额", initial: "100%"},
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

	case viewBackup:
		switch key {
		case "q", "esc":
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
				modalFieldSpec{label: "用户名", initial: def, placeholder: "Alice_01"},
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
		case "f":
			m.logTab = 5
			return m.switchView(viewLogs)
		case "q", "esc":
			return m.switchView(viewDashboard)
		case "p":
			return m.sshPolicyPrompt()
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
		if key == "g" {
			m.monitorGPU = !m.monitorGPU
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewMonitor, 0))
		}
		if key == "p" {
			return m.openModal(modalApplyGPU, "应用用户 GPU 预设调度策略", "支持 shared / single-gpu / multi-gpu / cpu-only（自动写入高危审计）", "",
				modalFieldSpec{label: "用户名", placeholder: "Alice_01"},
				modalFieldSpec{label: "预设策略", placeholder: "shared / single-gpu / multi-gpu / cpu-only"},
				modalFieldSpec{label: "GPU 卡号列表 (可选)", placeholder: "0 或 0,1"},
			), nil
		}
		if key == "q" || key == "esc" {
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
		case "f":
			m.logTab = 5
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		case "q", "esc":
			return m.switchView(viewDashboard)
		case "f1", "a":
			m.logTab = 0
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		case "f2", "s":
			m.logTab = 1
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		case "f3", "h":
			m.logTab = 2
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		case "f4", "d":
			m.logTab = 3
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		case "v":
			if m.logTab == 4 {
				m.riskFilter = (m.riskFilter + 1) % len(riskResultFilters)
				m.loading = true
				return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
			}
		case "f5", "x":
			m.logTab = 4
			m.riskFilter = 0
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd

	case viewSMB:
		if key == "q" || key == "esc" {
			return m.switchView(viewDashboard)
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd

	case viewActions:
		switch key {
		case "q", "esc":
			return m.switchView(viewDashboard)
		case "t":
			m.opsTab = 0
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
		case "n":
			m.opsTab = 1
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
		case "m":
			m.opsTab = 2
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
		case "b":
			m.opsTab = 3
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
		case "a":
			m.opsTab = 4
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd

	case viewReports:
		switch key {
		case "i":
			m.reportTab = 5
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		case "q", "esc":
			return m.switchView(viewDashboard)
		case "s":
			m.reportTab = 0
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		case "d":
			m.reportTab = 1
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		case "u":
			m.reportTab = 2
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		case "a":
			m.reportTab = 3
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		case "j":
			m.reportTab = 4
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		case "e":
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
				out, err := m.backend.ExportReportMarkdown()
				return actionDoneMsg{summary: nonEmpty(out, "已导出纯文本 Markdown 运维报告"), err: err}
			})
		}
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd
	}

	return m, nil
}
