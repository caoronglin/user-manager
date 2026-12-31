package main

import (
	"fmt"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/mattn/go-runewidth"
	"strings"
	"unicode"
)

type jumpEntry struct {
	id           viewID
	group, words string
}

var jumpEntries = []jumpEntry{{viewDashboard, "概览", "doctor 体检 健康 overview"}, {viewUsers, "账号", "user account 密码 配额 limits"}, {viewBackup, "数据", "backup restore 恢复 快照 压缩"}, {viewSSH, "安全", "ssh fail2ban 封禁 IP"}, {viewSMB, "数据", "smb storage 共享 磁盘"}, {viewMonitor, "运行", "monitor gpu 监控"}, {viewLogs, "安全", "log audit 诊断 日志"}, {viewActions, "运行", "ops timer cron 运维 定时"}, {viewReports, "概览", "report job 报告 作业"}}

func (m model) smallTerminal() bool { return m.width < 46 || m.height < 19 }
func boundScreen(s string, w, h int) string {
	if w <= 0 || h <= 0 {
		return ""
	}
	l := strings.Split(s, "\n")
	if len(l) > h {
		l = l[:h]
	}
	for i, x := range l {
		if lipgloss.Width(x) > w {
			l[i] = truncateWidth(stripANSI(x), w)
		}
	}
	return strings.Join(l, "\n")
}
func (m model) smallView() string {
	return boundScreen(fmt.Sprintf("终端尺寸不足 %d×%d\n请放大至至少 46×19\n保留当前页面；Ctrl+C 退出", m.width, m.height), m.width, m.height)
}
func (m model) jumpMatches() []jumpEntry {
	q := strings.ToLower(strings.TrimSpace(m.jumpQuery))
	var res []jumpEntry
	for _, it := range jumpEntries {
		if strings.Contains(strings.ToLower(navLabels[int(it.id)]+" "+it.group+" "+it.words), q) {
			res = append(res, it)
		}
	}
	return res
}
func (m model) jumpKey(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	a := m.jumpMatches()
	switch k.String() {
	case "ctrl+c":
		return m, tea.Quit
	case "esc", "ctrl+k":
		m.jumpOpen = false
	case "up", "shift+tab":
		if len(a) > 0 {
			m.jumpCursor = (m.jumpCursor + len(a) - 1) % len(a)
		}
	case "down", "tab":
		if len(a) > 0 {
			m.jumpCursor = (m.jumpCursor + 1) % len(a)
		}
	case "enter":
		if len(a) > 0 {
			m.jumpOpen = false
			return m.switchView(a[m.jumpCursor].id)
		}
	case "backspace", "ctrl+h":
		r := []rune(m.jumpQuery)
		if len(r) > 0 {
			m.jumpQuery = string(r[:len(r)-1])
		}
		m.jumpCursor = 0
	case "ctrl+u":
		m.jumpQuery = ""
		m.jumpCursor = 0
	default:
		if k.Type == tea.KeyRunes && !k.Alt {
			for _, r := range k.Runes {
				if unicode.IsPrint(r) && len([]rune(m.jumpQuery)) < 48 {
					m.jumpQuery += string(r)
				}
			}
			m.jumpCursor = 0
		}
	}
	return m, nil
}
func (m model) jumpView() string {
	w := min(64, m.width-4)
	var b strings.Builder
	b.WriteString(titleStyle.Render("跳转到页面") + " · 仅导航，不执行命令\n搜索 › " + truncateWidth(m.jumpQuery+"▏", w-13) + "\n\n")
	a := m.jumpMatches()
	if len(a) == 0 {
		b.WriteString("没有匹配项 · Ctrl+U 清空\n")
	}
	for i, it := range a {
		l := "  " + it.group + " · " + navLabels[int(it.id)]
		if i == m.jumpCursor {
			l = navActiveStyle.Render("› " + strings.TrimSpace(l))
		}
		b.WriteString(l + "\n")
	}
	b.WriteString("\n↑↓/Tab 选择 · Enter 打开 · Esc 返回")
	return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center, modalStyle.Copy().Width(w).Render(b.String()))
}
func (m model) readerPage() int { return max(1, m.height-9) }
func (m model) readerLines(s string) []string {
	return strings.Split(runewidth.Wrap(stripANSI(strings.TrimSpace(s)), max(1, min(90, m.width-4)-4)), "\n")
}
func (m model) readerView(title, s string) string {
	a := m.readerLines(s)
	n := m.readerPage()
	i := min(max(0, m.readerOffset), max(0, len(a)-n))
	j := min(i+n, len(a))
	f := fmt.Sprintf("%d–%d/%d · ↑↓ PgUp/PgDn · Esc", i+1, j, len(a))
	b := titleStyle.Render(title) + "\n" + strings.Join(a[i:j], "\n") + "\n" + mutedStyle.Render(f)
	return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center, modalStyle.Copy().Width(min(90, m.width-4)).Render(b))
}
func (m *model) readerMove(k, body string) bool {
	hi := max(0, len(m.readerLines(body))-m.readerPage())
	m.readerOffset = min(max(0, m.readerOffset), hi)
	switch k {
	case "down", "j":
		m.readerOffset++
	case "up", "k":
		m.readerOffset--
	case "pgdown", " ":
		m.readerOffset += m.readerPage()
	case "pgup":
		m.readerOffset -= m.readerPage()
	case "home":
		m.readerOffset = 0
	case "end":
		m.readerOffset = hi
	default:
		return false
	}
	m.readerOffset = min(max(0, m.readerOffset), hi)
	return true
}
func (m model) sshPolicyPrompt() (tea.Model, tea.Cmd) {
	return m.openModal(modalSSHPolicy, "确认修改当前主机 SSH 策略", "需管理员授权，仅影响运行此 TUI 的主机。", "", modalFieldSpec{label: "确认", placeholder: "键入 APPLY；Esc 取消"}), nil
}
func (m model) confirmSSH(v []string) (tea.Model, tea.Cmd) {
	if len(v) != 1 || v[0] != "APPLY" {
		m.modalErr = "尚未执行。请输入 APPLY 或按 Esc 取消"
		return m, nil
	}
	m.modal = modalNone
	m.loading = true
	return m, tea.Batch(m.spinner.Tick, func() tea.Msg {
		out, err := m.backend.SSHConfigurePolicy()
		if err != nil {
			return actionDoneMsg{summary: "SSH 策略未成功：" + nonEmpty(out, err.Error()), err: err}
		}
		return actionDoneMsg{summary: nonEmpty(out, "SSH 策略已应用至当前主机")}
	})
}
func (m model) formActionLabels() (string, string) {
	if m.inputFocus < len(m.inputs)-1 {
		return "[Enter] 下一项", "[Esc] 取消"
	}
	return "[Enter] 确认", "[Esc] 取消"
}
