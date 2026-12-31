package main

import (
	"fmt"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
)

// rect represents a 0-indexed inclusive-start, exclusive-end terminal cell box.
type rect struct {
	x1, y1, x2, y2 int
}

func (r rect) contains(x, y int) bool {
	return x >= r.x1 && x < r.x2 && y >= r.y1 && y < r.y2
}

// bodyOrigin returns the top-left (x, y) of the main body area (right of sidebar or below compact tabs).
func (m model) bodyOrigin() (int, int) {
	if m.width >= 98 {
		// sidebarStyle has Width(22) + 2 border cols = 24, plus 1 space separator.
		return 25, 2
	}
	// Compact tab bar occupies row Y=2; body starts at Y=3.
	return 0, 3
}

// hitNavSidebar returns the clicked viewID if (x, y) hits a wide-mode sidebar item.
func (m model) hitNavSidebar(x, y int) (viewID, bool) {
	if m.width < 98 {
		return 0, false
	}
	// Sidebar occupies x in [0, 24), y starts at 2 (top border), y=3 title, y=4 blank, y=5..13 items.
	if x < 1 || x >= 23 {
		return 0, false
	}
	idx := y - 5
	if idx >= 0 && idx < len(navLabels) {
		return viewID(idx), true
	}
	return 0, false
}

// hitNavCompact returns the clicked viewID if (x, y) hits a compact-mode top tab.
func (m model) hitNavCompact(x, y int) (viewID, bool) {
	if m.width >= 98 || y != 2 {
		return 0, false
	}
	curX := 0
	for i, lbl := range navCompactLabels {
		var rendered string
		if viewID(i) == m.activeView {
			rendered = tabActiveStyle.Render(lbl)
		} else {
			rendered = tabItemStyle.Render(lbl)
		}
		w := lipgloss.Width(rendered)
		if x >= curX && x < curX+w {
			return viewID(i), true
		}
		curX += w
	}
	return 0, false
}

// handleMouse routes all mouse events cleanly within the MVU Update loop.
func (m model) handleMouse(msg tea.MouseMsg) (tea.Model, tea.Cmd) {
	// 1. Help overlay: any left-click closes it.
	if m.showHelp {
		if msg.Action == tea.MouseActionPress && msg.Button == tea.MouseButtonLeft {
			m.showHelp = false
		}
		return m, nil
	}

	// 2. Modal overlay: focus clicked input or submit/cancel.
	if m.modal != modalNone {
		return m.handleModalMouse(msg)
	}

	// 3. Mouse wheel scrolling.
	if msg.Button == tea.MouseButtonWheelUp || msg.Button == tea.MouseButtonWheelDown {
		return m.handleWheelMouse(msg)
	}

	// Only handle left-button press for clicks.
	if msg.Action != tea.MouseActionPress || msg.Button != tea.MouseButtonLeft {
		return m, nil
	}

	// 4. Global navigation (sidebar or compact tab bar).
	if v, ok := m.hitNavSidebar(msg.X, msg.Y); ok {
		return m.switchView(v)
	}
	if v, ok := m.hitNavCompact(msg.X, msg.Y); ok {
		return m.switchView(v)
	}

	// 5. Footer bar quick actions (bottom row).
	if m.height > 4 && msg.Y == m.height-1 {
		return m.handleFooterMouse(msg.X)
	}

	// 6. View-specific clickable regions.
	bx, by := m.bodyOrigin()
	cw := m.contentWidth()
	ch := m.contentHeight()

	switch m.activeView {
	case viewDashboard:
		return m.handleDashboardMouse(msg.X, msg.Y, bx, by, cw)
	case viewUsers:
		return m.handleUsersMouse(msg.X, msg.Y, bx, by, cw, ch)
	case viewBackup:
		return m.handleBackupMouse(msg.X, msg.Y, bx, by)
	case viewSSH:
		return m.handleSSHMouse(msg.X, msg.Y, bx, by)
	case viewMonitor:
		return m.handleMonitorMouse(msg.X, msg.Y, bx, by)
	case viewLogs:
		return m.handleTabBarMouse(msg.X, msg.Y, bx, by, "审计与诊断", []struct{ key, name string }{
			{"a", "审计"}, {"s", "SSH"}, {"h", "配额"}, {"d", "体检"}, {"x", "高危"}, {"f", "封禁"},
		}, m.logTab, func(idx int) (tea.Model, tea.Cmd) {
			m.logTab = idx
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewLogs, m.logTab))
		})
	case viewActions:
		return m.handleTabBarMouse(msg.X, msg.Y, bx, by, "运维中心", []struct{ key, name string }{
			{"t", "定时"}, {"n", "网络"}, {"m", "多主机"}, {"b", "备份"}, {"a", "动作"},
		}, m.opsTab, func(idx int) (tea.Model, tea.Cmd) {
			m.opsTab = idx
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewActions, m.opsTab))
		})
	case viewReports:
		return m.handleReportsMouse(msg.X, msg.Y, bx, by)
	}

	return m, nil
}

func (m model) handleWheelMouse(msg tea.MouseMsg) (tea.Model, tea.Cmd) {
	if m.activeView == viewUsers {
		list := m.filteredUsers()
		if len(list) == 0 {
			return m, nil
		}
		if msg.Button == tea.MouseButtonWheelUp && m.userCursor > 0 {
			m.userCursor--
			if u, ok := m.selectedUser(); ok {
				return m, m.loadUserDetailCmd(u.Username)
			}
		} else if msg.Button == tea.MouseButtonWheelDown && m.userCursor < len(list)-1 {
			m.userCursor++
			if u, ok := m.selectedUser(); ok {
				return m, m.loadUserDetailCmd(u.Username)
			}
		}
		return m, nil
	}
	if m.activeView == viewSMB || m.activeView == viewMonitor || m.activeView == viewLogs || m.activeView == viewActions || m.activeView == viewReports {
		var cmd tea.Cmd
		m.viewport, cmd = m.viewport.Update(msg)
		return m, cmd
	}
	return m, nil
}

func (m model) handleModalMouse(msg tea.MouseMsg) (tea.Model, tea.Cmd) {
	if msg.Action != tea.MouseActionPress || msg.Button != tea.MouseButtonLeft {
		return m, nil
	}
	boxW := min(68, max(44, m.width-10))
	// Estimate modal box height: border(2) + padding(2) + title(1) + hint + err + blank + inputs + blank + footer
	innerLines := 1
	if m.modalHint != "" {
		innerLines++
	}
	if m.modalErr != "" {
		innerLines += 2
	}
	innerLines++ // blank before inputs
	inputStartOffset := innerLines
	innerLines += len(m.inputs)
	innerLines += 2 // blank + action footer
	boxH := innerLines + 4

	startX := max(0, (m.width-boxW)/2)
	startY := max(0, (m.height-boxH)/2)
	boxRect := rect{startX, startY, startX + boxW, startY + boxH}

	// Click outside modal cancels it.
	if !boxRect.contains(msg.X, msg.Y) {
		m.clearModalSecrets()
		m.modal = modalNone
		m.modalErr = ""
		return m, nil
	}

	// Relative Y inside modal content (after 1 border + 1 top padding = 2 rows).
	relY := msg.Y - (startY + 2)
	if relY >= inputStartOffset && relY < inputStartOffset+len(m.inputs) {
		idx := relY - inputStartOffset
		if idx != m.inputFocus && idx >= 0 && idx < len(m.inputs) {
			m.inputs[m.inputFocus].Blur()
			m.inputFocus = idx
			m.inputs[m.inputFocus].Focus()
		}
		return m, nil
	}

	// Bottom action line inside modal: left half = confirm/next, right half = cancel.
	if relY >= inputStartOffset+len(m.inputs) {
		relX := msg.X - startX
		if relX >= (boxW*2)/3 {
			m.clearModalSecrets()
			m.modal = modalNone
			m.modalErr = ""
			return m, nil
		}
		return m.submitModal()
	}
	return m, nil
}

func (m model) handleFooterMouse(x int) (tea.Model, tea.Cmd) {
	// Footer items: "1-9 切页  Tab 下一视图  r 刷新  ? 帮助  c 经典CLI  Q/Ctrl+C 退出"
	// Approximate horizontal zones starting at X=1 (1 border/padding):
	switch {
	case x >= 11 && x < 23:
		next := (int(m.activeView) + 1) % len(navLabels)
		return m.switchView(viewID(next))
	case x >= 23 && x < 31:
		return m.switchView(m.activeView)
	case x >= 31 && x < 39:
		m.showHelp = true
		return m, nil
	case x >= 39 && x < 50:
		return m, m.backend.ClassicMenuTeaCmd(func(err error) tea.Msg {
			return classicExecDoneMsg{err: err}
		})
	case x >= 50 && x < 65:
		return m, tea.Quit
	}
	return m, nil
}

func (m model) handleDashboardMouse(x, y, bx, by, cw int) (tea.Model, tea.Cmd) {
	if m.width < 100 {
		return m, nil
	}
	colW := (cw - 4) / 2
	rightX := bx + colW + 3 // left box (colW + 2 border) + 1 space
	if x < rightX {
		return m, nil
	}
	// Right panel shortcut rows (relative to by+1 border):
	// +0 title, +1 users, +2 format, +3 ssh, +4 blank, +5 shortcut title,
	// +6: n 新建托管用户 | b 执行高压缩备份
	// +7: s 部署SSH | h 配额健康体检
	// +8: c 经典菜单 | ? 帮助
	relY := y - (by + 1)
	relX := x - (rightX + 2)
	switch relY {
	case 6:
		if relX < 22 {
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'n'}})
		}
		return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'b'}})
	case 7:
		if relX < 22 {
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'s'}})
		}
		return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'h'}})
	case 8:
		if relX < 22 {
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'c'}})
		}
		m.showHelp = true
		return m, nil
	}
	return m, nil
}

func (m model) handleUsersMouse(x, y, bx, by, cw, ch int) (tea.Model, tea.Cmd) {
	leftW := cw
	rightX := bx
	if cw >= 104 {
		leftW = (cw * 52) / 100
		rightX = bx + leftW + 3
	}

	// Click inside left user list panel
	if cw < 104 || x < rightX {
		relY := y - (by + 1)
		// +0: title & filter bar, +1: header, +2: separator, +3..: user rows
		if relY == 0 {
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'/'}})
		}
		filtered := m.filteredUsers()
		maxRows := max(5, ch-10)
		start := 0
		if m.userCursor >= maxRows {
			start = m.userCursor - maxRows + 1
		}
		rowIdx := relY - 3
		if rowIdx >= 0 && rowIdx < maxRows && start+rowIdx < len(filtered) {
			m.userCursor = start + rowIdx
			if u, ok := m.selectedUser(); ok {
				return m, m.loadUserDetailCmd(u.Username)
			}
		}
		return m, nil
	}

	// Click inside right detail panel action buttons (bottom 2 lines before padding/bottom)
	relX := x - (rightX + 2)
	// Count lines in detail panel to locate action rows deterministically.
	if _, ok := m.selectedUser(); ok {
		// Detail lines: title(1) + user(1) + uid(1) + home(1) + groups(1) + optional quota/resource/info + blank + "操作键位" + row1 + row2
		line := 5
		if m.userQuota != "" {
			line++
		}
		if m.userResource != "" {
			line += strings.Count(m.userResource, "\n") + 1
		}
		if m.userInfo != "" {
			line += 1 + strings.Count(m.userInfo, "\n") + 1
		}
		actionRow1 := by + 1 + line + 2
		actionRow2 := actionRow1 + 1
		if y == actionRow1 {
			switch {
			case relX < 10:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'n'}})
			case relX < 20:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'p'}})
			case relX < 30:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'g'}})
			default:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'l'}})
			}
		}
		if y == actionRow2 {
			switch {
			case relX < 17:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'x'}})
			case relX < 29:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'b'}})
			case relX < 41:
				return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'D'}})
			default:
				return m.switchView(viewDashboard)
			}
		}
	}
	return m, nil
}

func (m model) handleBackupMouse(x, y, bx, by int) (tea.Model, tea.Cmd) {
	// Top box: by+1 is title, by+3 is format chips row, by+6 is shortcut row.
	if y == by+3 {
		curX := bx + 2 + lipgloss.Width("  当前归档格式 (按 f 切换): ")
		for i, f := range m.backupFormats {
			var rendered string
			if i == m.backupFmtIdx {
				rendered = tabActiveStyle.Render(f)
			} else {
				rendered = tabItemStyle.Render(f)
			}
			w := lipgloss.Width(rendered)
			if x >= curX && x < curX+w {
				m.backupFmtIdx = i
				m.toast = "已切换备份归档格式为: " + m.backupFormats[m.backupFmtIdx]
				m.toastErr = false
				return m, nil
			}
			curX += w + 1
		}
	} else if y == by+5 {
		relX := x - (bx + 2)
		switch {
		case relX >= 10 && relX < 26:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'f'}})
		case relX >= 26 && relX < 43:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'b'}})
		case relX >= 43 && relX < 68:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'v'}})
		case relX >= 68:
			return m.switchView(viewBackup)
		}
	}
	return m, nil
}

func (m model) handleSSHMouse(x, y, bx, by int) (tea.Model, tea.Cmd) {
	// Shortcut row in top box is at by+7.
	if y == by+4 {
		relX := x - (bx + 2)
		switch {
		case relX >= 10 && relX < 26:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'p'}})
		case relX >= 26 && relX < 41:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'t'}})
		case relX >= 41 && relX < 56:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'k'}})
		case relX >= 56 && relX < 67:
			return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'u'}})
		case relX >= 67:
			return m.switchView(viewSSH)
		}
	}
	return m, nil
}

func (m model) handleMonitorMouse(x, y, bx, by int) (tea.Model, tea.Cmd) {
	if y != by+1 {
		return m, nil
	}
	curX := bx + 2 + lipgloss.Width(sectionTitleStyle.Render("系统实时监控与 GPU 调度")) + 3
	modeLabel := tabActiveStyle.Render("[g] 系统监控")
	if m.monitorGPU {
		modeLabel = tabActiveStyle.Render("[g] GPU与预设调度")
	}
	wMode := lipgloss.Width(modeLabel)
	if x >= curX && x < curX+wMode {
		return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'g'}})
	}
	curX += wMode + 2

	autoLabel := okStyle.Render("自动刷新:开(t)")
	if !m.autoMonitor {
		autoLabel = warnStyle.Render("自动刷新:关(t)")
	}
	wAuto := lipgloss.Width(autoLabel)
	if x >= curX && x < curX+wAuto {
		return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'t'}})
	}
	curX += wAuto + 2

	if x >= curX && x < curX+15 {
		return m.updateMainKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'p'}})
	}
	if x >= curX+15 {
		return m.switchView(viewMonitor)
	}
	return m, nil
}

func (m model) handleTabBarMouse(x, y, bx, by int, title string, items []struct{ key, name string }, activeIdx int, onSelect func(int) (tea.Model, tea.Cmd)) (tea.Model, tea.Cmd) {
	if y != by+1 {
		return m, nil
	}
	curX := bx + 2 + lipgloss.Width(sectionTitleStyle.Render(title)) + 3
	for i, lb := range items {
		txt := fmt.Sprintf("[%s] %s", lb.key, lb.name)
		var rendered string
		if i == activeIdx {
			rendered = tabActiveStyle.Render(txt)
		} else {
			rendered = tabItemStyle.Render(txt)
		}
		w := lipgloss.Width(rendered)
		if x >= curX && x < curX+w {
			return onSelect(i)
		}
		curX += w + 1
	}
	return m, nil
}

func (m model) handleReportsMouse(x, y, bx, by int) (tea.Model, tea.Cmd) {
	items := []struct{ key, name string }{
		{"s", "综合"}, {"d", "配额"}, {"u", "资源"}, {"a", "审计"}, {"j", "作业"}, {"i", "ulimit"},
	}
	if y != by+1 {
		return m, nil
	}
	curX := bx + 2 + lipgloss.Width(sectionTitleStyle.Render("运维巡检报告")) + 3
	for i, lb := range items {
		txt := fmt.Sprintf("[%s] %s", lb.key, lb.name)
		var rendered string
		if i == m.reportTab {
			rendered = tabActiveStyle.Render(txt)
		} else {
			rendered = tabItemStyle.Render(txt)
		}
		w := lipgloss.Width(rendered)
		if x >= curX && x < curX+w {
			m.reportTab = i
			m.loading = true
			return m, tea.Batch(m.spinner.Tick, m.loadTextViewCmd(viewReports, m.reportTab))
		}
		curX += w + 1
	}
	// Trailing "  e 导出MD"
	if x >= curX && x < curX+18 {
		m.loading = true
		return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
			out, err := m.backend.ExportReportMarkdown()
			return actionDoneMsg{summary: nonEmpty(out, "已导出纯文本 Markdown 运维报告"), err: err}
		})
	}
	return m, nil
}
