package main

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/lipgloss"
)

func (m model) renderDashboardView(w, h int) string {
	var left strings.Builder
	left.WriteString(sectionTitleStyle.Render("系统体检 (Doctor)") + "\n")
	if m.doctorErr != "" && len(m.doctor.Checks) == 0 {
		left.WriteString(dangerStyle.Render(m.doctorErr) + "\n")
	} else if len(m.doctor.Checks) > 0 {
		left.WriteString(fmt.Sprintf("  %s  %s  %s\n\n",
			okStyle.Render(fmt.Sprintf("通过 %d", m.doctor.Summary.Pass)),
			warnStyle.Render(fmt.Sprintf("警告 %d", m.doctor.Summary.Warn)),
			dangerStyle.Render(fmt.Sprintf("失败 %d", m.doctor.Summary.Fail)),
		))
		maxItems := max(4, h-10)
		detailW := max(12, w/2-28)
		if w < 100 {
			detailW = max(16, w-30)
		}
		for i, c := range m.doctor.Checks {
			if i >= maxItems {
				left.WriteString(mutedStyle.Render(fmt.Sprintf("  … 其余 %d 项可在[7 审计与日志 -> d Doctor]查看", len(m.doctor.Checks)-maxItems)))
				break
			}
			left.WriteString(fmt.Sprintf("  %s %s %s\n",
				renderStatusPill(c.Status),
				padRightWidth(c.Check, 18),
				truncateWidth(c.Detail, detailW),
			))
		}
	} else {
		left.WriteString(mutedStyle.Render(nonEmpty(m.doctorRaw, "正在采集系统健康指标...")))
	}

	var right strings.Builder
	right.WriteString(sectionTitleStyle.Render("快速运维总览") + "\n")
	activeCnt, disabledCnt := 0, 0
	for _, u := range m.users {
		if strings.EqualFold(u.Status, "disabled") {
			disabledCnt++
		} else {
			activeCnt++
		}
	}
	right.WriteString(fmt.Sprintf("  托管用户: %s  (%s / %s)\n",
		titleStyle.Render(fmt.Sprintf("%d", len(m.users))),
		okStyle.Render(fmt.Sprintf("活跃 %d", activeCnt)),
		dangerStyle.Render(fmt.Sprintf("停用 %d", disabledCnt)),
	))
	right.WriteString(fmt.Sprintf("  备份格式: %s (.tar.zst / squashfs / cram / xz)\n", titleStyle.Render(m.backupFormats[m.backupFmtIdx])))
	right.WriteString(fmt.Sprintf("  SSH 防爆破: %s\n", truncateWidth(nonEmpty(m.sshSnap.PolicyLine, "阈值=3次/300s, 封禁=300s (已失败3次，该IP将被封禁5分钟)"), max(24, w/2-18))))
	right.WriteString("\n" + sectionTitleStyle.Render("常用快捷键") + "\n")
	right.WriteString("  " + keyHintStyle.Render("n") + " 新建托管用户      " + keyHintStyle.Render("b") + " 执行高压缩备份\n")
	right.WriteString("  " + keyHintStyle.Render("s") + " 部署SSH 3次封禁   " + keyHintStyle.Render("h") + " 配额健康体检\n")
	right.WriteString("  " + keyHintStyle.Render("c") + " 打开经典交互菜单  " + keyHintStyle.Render("?") + " 快捷键帮助\n\n")
	right.WriteString(sectionTitleStyle.Render("主机实时指标") + "\n")
	if m.procMetrics.MemTotalGiB > 0 {
		right.WriteString(fmt.Sprintf("  内存: %s  (%.1f / %.1f GiB)\n",
			renderProgressBar(m.procMetrics.MemPct, 18),
			m.procMetrics.MemUsedGiB, m.procMetrics.MemTotalGiB))
	}
	if m.procMetrics.Load != "" {
		right.WriteString(fmt.Sprintf("  负载: %s   运行时长: %s\n",
			titleStyle.Render(m.procMetrics.Load),
			mutedStyle.Render(nonEmpty(m.procMetrics.Uptime, "-"))))
	} else {
		right.WriteString(mutedStyle.Render("  " + nonEmpty(m.procMetrics.Summary, "读取中...")))
	}

	if w >= 100 {
		colW := (w - 3) / 2
		rColW := w - colW - 3
		innerH := max(8, h-2)
		lBox := panelStyle.Copy().Width(colW).Height(innerH).Render(fitPanelLines(left.String(), colW-4, innerH))
		rBox := panelStyle.Copy().Width(rColW).Height(innerH).Render(fitPanelLines(right.String(), rColW-4, innerH))
		return lipgloss.JoinHorizontal(lipgloss.Top, lBox, " ", rBox)
	}
	innerH := max(8, h-2)
	return panelStyle.Copy().Width(w).Height(innerH).Render(fitPanelLines(right.String()+"\n\n"+left.String(), w-4, innerH))
}

func (m model) renderUsersView(w, h int) string {
	filtered := m.filteredUsers()
	var list strings.Builder

	filterLabel := "全部"
	if m.userFilter != "" {
		filterLabel = "筛选: " + m.userFilter
	}
	list.WriteString(fmt.Sprintf("%s  %s\n",
		sectionTitleStyle.Render(fmt.Sprintf("托管用户列表 (%d/%d)", len(filtered), len(m.users))),
		tealStyle.Render("["+filterLabel+" | /]"),
	))

	homeColW := 22
	if w >= 120 {
		homeColW = 28
	}
	headerRow := fmt.Sprintf("  %s %s %s %s",
		padRightWidth("用户名", 14),
		padRightWidth("UID", 7),
		padRightWidth("状态", 10),
		padRightWidth("主目录", homeColW),
	)
	list.WriteString(mutedStyle.Render(headerRow) + "\n")
	list.WriteString(mutedStyle.Render(strings.Repeat("─", max(20, min(w-4, 14+7+10+homeColW+6)))) + "\n")

	if len(filtered) == 0 {
		list.WriteString(mutedStyle.Render("  暂无匹配用户（按 n 新建，按 / 清除筛选）\n"))
	} else {
		maxRows := max(5, h-10)
		start := 0
		if m.userCursor >= maxRows {
			start = m.userCursor - maxRows + 1
		}
		for i := start; i < len(filtered) && i < start+maxRows; i++ {
			u := filtered[i]
			rowText := fmt.Sprintf("%s %s %s %s",
				padRightWidth(u.Username, 14),
				padRightWidth(u.UID, 7),
				padRightWidth(u.Status, 10),
				truncateWidth(u.Home, homeColW),
			)
			if i == m.userCursor {
				list.WriteString(navActiveStyle.Copy().Render("▸ "+rowText) + "\n")
			} else {
				list.WriteString("  " + rowText + "\n")
			}
		}
		if len(filtered) > maxRows {
			list.WriteString(mutedStyle.Render(fmt.Sprintf("  [%d/%d] ↑/↓ PgUp/PgDn 翻页", m.userCursor+1, len(filtered))) + "\n")
		}
	}

	var detail strings.Builder
	detail.WriteString(sectionTitleStyle.Render("选中用户详情与运维操作") + "\n")
	if u, ok := m.selectedUser(); ok {
		detail.WriteString(fmt.Sprintf("  用户: %s  (%s)\n", titleStyle.Render(u.Username), renderStatusPill(u.Status)))
		detail.WriteString(fmt.Sprintf("  UID:  %s   Shell: %s\n", u.UID, u.Shell))
		detail.WriteString(fmt.Sprintf("  目录: %s\n", u.Home))
		detail.WriteString(fmt.Sprintf("  用户组: %s\n", u.Groups))
		if m.userQuota != "" {
			detail.WriteString(fmt.Sprintf("  磁盘配额: %s\n", okStyle.Render(m.userQuota)))
		}
		if m.userResource != "" {
			detail.WriteString(mutedStyle.Render("  "+strings.ReplaceAll(m.userResource, "\n", "\n  ")) + "\n")
		}
		if m.userInfo != "" {
			detail.WriteString("\n" + mutedStyle.Render(m.userInfo) + "\n")
		}
		detail.WriteString("\n" + sectionTitleStyle.Render("操作键位") + "\n")
		detail.WriteString("  " + keyHintStyle.Render("n") + " 新建  " +
			keyHintStyle.Render("p") + " 改密码  " + keyHintStyle.Render("i") + " ulimit  " +
			keyHintStyle.Render("g") + " 改配额  " +
			keyHintStyle.Render("l") + " CPU/内存限制\n")
		detail.WriteString("  " + keyHintStyle.Render("x") + " 停用/恢复账号  " +
			keyHintStyle.Render("b") + " 立即备份  " +
			keyHintStyle.Render("D") + " 安全删除  " +
			keyHintStyle.Render("q/Esc") + " 返回\n")
	} else {
		detail.WriteString(mutedStyle.Render("  请使用 ↑/↓ 选择用户，或按 n 创建新用户。\n"))
	}

	if w >= 104 {
		leftW := (w * 52) / 100
		rightW := w - leftW - 3
		innerH := max(8, h-2)
		return lipgloss.JoinHorizontal(lipgloss.Top,
			panelStyle.Copy().Width(leftW).Height(innerH).Render(fitPanelLines(list.String(), leftW-4, innerH)),
			" ",
			panelStyle.Copy().Width(rightW).Height(innerH).Render(fitPanelLines(detail.String(), rightW-4, innerH)),
		)
	}
	innerH := max(8, h-2)
	return panelStyle.Copy().Width(w).Height(innerH).Render(fitPanelLines(list.String()+"\n"+detail.String(), w-4, innerH))
}

func (m model) renderBackupView(w, h int) string {
	var out strings.Builder
	out.WriteString(sectionTitleStyle.Render("高压缩备份与校验中心") + "\n\n")

	out.WriteString("  当前归档格式 (按 f 切换): ")
	for i, f := range m.backupFormats {
		if i == m.backupFmtIdx {
			out.WriteString(tabActiveStyle.Render(f) + " ")
		} else {
			out.WriteString(tabItemStyle.Render(f) + " ")
		}
	}
	out.WriteString("\n  " +
		keyHintStyle.Render("f") + " 切换格式   " +
		keyHintStyle.Render("b") + " 立即备份   " +
		keyHintStyle.Render("v") + " SHA256校验   " +
		keyHintStyle.Render("f") + " Fail2ban 详情   " + keyHintStyle.Render("r") + " 刷新")

	var left strings.Builder
	left.WriteString(sectionTitleStyle.Render("已备份用户与定时计划") + "\n")
	left.WriteString(cleanAndColorizeOutput(nonEmpty(m.backupList, "暂无备份用户记录")) + "\n\n")
	left.WriteString(sectionTitleStyle.Render("定时备份计划") + "\n")
	left.WriteString(cleanAndColorizeOutput(nonEmpty(m.backupSched, "无定时任务")))

	var right strings.Builder
	uname := ""
	if u, ok := m.selectedUser(); ok {
		uname = u.Username
	}
	right.WriteString(sectionTitleStyle.Render("用户备份快照 "+nonEmpty(uname, "")) + "\n")
	right.WriteString(cleanAndColorizeOutput(nonEmpty(m.backupUserDetail, "未选中用户，按 b 指定用户执行备份。")))

	topInnerH := 5
	topBox := panelStyle.Copy().Width(w).Height(topInnerH).Render(fitPanelLines(out.String(), w-4, topInnerH))
	botInnerH := max(6, h-topInnerH-4)
	if w >= 100 {
		colW := (w - 3) / 2
		rColW := w - colW - 3
		cols := lipgloss.JoinHorizontal(lipgloss.Top,
			panelStyle.Copy().Width(colW).Height(botInnerH).Render(fitPanelLines(left.String(), colW-4, botInnerH)),
			" ",
			panelStyle.Copy().Width(rColW).Height(botInnerH).Render(fitPanelLines(right.String(), rColW-4, botInnerH)),
		)
		return lipgloss.JoinVertical(lipgloss.Left, topBox, cols)
	}
	return lipgloss.JoinVertical(lipgloss.Left, topBox, panelStyle.Copy().Width(w).Height(botInnerH).Render(fitPanelLines(left.String()+"\n\n"+right.String(), w-4, botInnerH)))
}

func (m model) renderSSHView(w, h int) string {
	var top strings.Builder
	top.WriteString(sectionTitleStyle.Render("SSH 防爆破守卫") + "\n")
	top.WriteString("  " + tealStyle.Render("策略:") + " " + nonEmpty(m.sshSnap.PolicyLine, "阈值=3次/300s, 封禁=300s") + "\n\n")
	top.WriteString("  " +
		keyHintStyle.Render("p") + " 部署策略   " +
		keyHintStyle.Render("t") + " 模拟失败   " +
		keyHintStyle.Render("k") + " 查IP状态   " +
		keyHintStyle.Render("u") + " 解封IP   " +
		keyHintStyle.Render("r") + " 刷新")

	var left strings.Builder
	left.WriteString(sectionTitleStyle.Render("当前追踪 / 封禁 IP") + "\n")
	if len(m.sshSnap.Entries) == 0 {
		left.WriteString(okStyle.Render("  当前无被封禁或观察中的 IP") + "\n")
	} else {
		for _, e := range m.sshSnap.Entries {
			left.WriteString(fmt.Sprintf("  %s %s %s\n", renderStatusPill(e.State), padRightWidth(e.IP, 18), e.Detail))
		}
	}
	left.WriteString("\n" + sectionTitleStyle.Render("sshd 基线摘要") + "\n")
	left.WriteString(cleanAndColorizeOutput(nonEmpty(m.sshSnap.SummaryText, "无摘要")))

	var right strings.Builder
	right.WriteString(sectionTitleStyle.Render("最近认证失败记录") + "\n")
	right.WriteString(cleanAndColorizeOutput(nonEmpty(m.sshSnap.FailuresRaw, "暂无最近认证失败日志")))

	topInnerH := 4
	topBox := panelStyle.Copy().Width(w).Height(topInnerH).Render(fitPanelLines(top.String(), w-4, topInnerH))
	botInnerH := max(6, h-topInnerH-4)
	if w >= 100 {
		colW := (w - 3) / 2
		rColW := w - colW - 3
		cols := lipgloss.JoinHorizontal(lipgloss.Top,
			panelStyle.Copy().Width(colW).Height(botInnerH).Render(fitPanelLines(left.String(), colW-4, botInnerH)),
			" ",
			panelStyle.Copy().Width(rColW).Height(botInnerH).Render(fitPanelLines(right.String(), rColW-4, botInnerH)),
		)
		return lipgloss.JoinVertical(lipgloss.Left, topBox, cols)
	}
	return lipgloss.JoinVertical(lipgloss.Left, topBox, panelStyle.Copy().Width(w).Height(botInnerH).Render(fitPanelLines(left.String()+"\n\n"+right.String(), w-4, botInnerH)))
}

func (m model) renderLogTabsHeader() string {
	labels := []struct {
		key  string
		name string
	}{
		{"a", "审计"},
		{"s", "SSH"},
		{"h", "配额"},
		{"d", "体检"},
		{"x", "高危"},
		{"f", "封禁"},
	}
	var parts []string
	for i, lb := range labels {
		txt := fmt.Sprintf("[%s] %s", lb.key, lb.name)
		if i == m.logTab {
			parts = append(parts, tabActiveStyle.Render(txt))
		} else {
			parts = append(parts, tabItemStyle.Render(txt))
		}
	}
	return strings.Join(parts, " ")
}

func (m model) renderReportTabsHeader() string {
	labels := []struct {
		key  string
		name string
	}{
		{"s", "综合"},
		{"d", "配额"},
		{"u", "资源"},
		{"a", "审计"},
		{"j", "作业"},
		{"i", "ulimit"},
	}
	var parts []string
	for i, lb := range labels {
		txt := fmt.Sprintf("[%s] %s", lb.key, lb.name)
		if i == m.reportTab {
			parts = append(parts, tabActiveStyle.Render(txt))
		} else {
			parts = append(parts, tabItemStyle.Render(txt))
		}
	}
	parts = append(parts, mutedStyle.Render("  e 导出MD"))
	return strings.Join(parts, " ")
}

func (m model) renderOpsTabsHeader() string {
	labels := []struct {
		key  string
		name string
	}{
		{"t", "定时"},
		{"n", "网络"},
		{"m", "多主机"},
		{"b", "备份"},
		{"a", "动作"},
	}
	var parts []string
	for i, lb := range labels {
		txt := fmt.Sprintf("[%s] %s", lb.key, lb.name)
		if i == m.opsTab {
			parts = append(parts, tabActiveStyle.Render(txt))
		} else {
			parts = append(parts, tabItemStyle.Render(txt))
		}
	}
	parts = append(parts, mutedStyle.Render("  c 经典CLI"))
	return strings.Join(parts, " ")
}

func (m model) renderViewportView(title string, vpContent string, w, h int, hint string) string {
	var b strings.Builder
	sp := m.viewport.ScrollPercent()
	pct := 100
	if !math.IsNaN(sp) && !math.IsInf(sp, 0) {
		pct = max(0, min(100, int(sp*100+0.5)))
	}
	b.WriteString(sectionTitleStyle.Render(title))
	if hint != "" {
		b.WriteString("   " + hint)
	}
	b.WriteString("   " + mutedStyle.Render(fmt.Sprintf("[%d%%]", pct)))
	b.WriteString("\n" + mutedStyle.Render(strings.Repeat("─", max(20, w-4))) + "\n")
	b.WriteString(vpContent)
	innerH := max(6, h-2)
	return panelStyle.Copy().Width(w).Height(innerH).Render(fitPanelLines(b.String(), w-4, innerH))
}

func (m model) renderHelpOverlay() string {
	var b strings.Builder
	b.WriteString(titleStyle.Render("快捷键与操作指南 (按 ? 或 Esc 关闭)") + "\n\n")
	b.WriteString(sectionTitleStyle.Render("全局导航") + "\n")
	b.WriteString("  " + keyHintStyle.Render("1-9") + "       切换对应功能视图        " + keyHintStyle.Render("Tab/Shift+Tab") + "  顺/逆序切换视图\n")
	b.WriteString("  " + keyHintStyle.Render("r") + "         刷新当前视图数据        " + keyHintStyle.Render("c") + "              进入经典交互菜单\n")
	b.WriteString("  " + keyHintStyle.Render("q / Esc") + "   返回概览（概览页 q 退出） " + keyHintStyle.Render("Q / Ctrl+C") + "     立即退出 TUI\n\n")
	b.WriteString(sectionTitleStyle.Render("用户管理 [2]") + "\n")
	b.WriteString("  " + keyHintStyle.Render("↑/↓ j/k") + "   选择用户（支持 PgUp/PgDn/Home/End）\n")
	b.WriteString("  " + keyHintStyle.Render("/") + "         搜索过滤   " + keyHintStyle.Render("n") + " 新建用户   " + keyHintStyle.Render("p") + " 改密码   " + keyHintStyle.Render("g") + " 改配额\n")
	b.WriteString("  " + keyHintStyle.Render("l") + "         CPU/内存限制   " + keyHintStyle.Render("x") + " 停用/恢复   " + keyHintStyle.Render("b") + " 备份   " + keyHintStyle.Render("D") + " 安全删除\n\n")
	b.WriteString(sectionTitleStyle.Render("备份 [3] · SSH [4] · 日志 [7]") + "\n")
	b.WriteString("  " + keyHintStyle.Render("f / b / v") + " 切换压缩格式 / 执行备份 / 校验全部 SHA256\n")
	b.WriteString("  " + keyHintStyle.Render("p / t / k / u") + " 部署 SSH 3次封禁策略 / 模拟失败 / 查状态 / 解封 IP\n")
	b.WriteString("  " + keyHintStyle.Render("a / s / h / d") + " 切换 审计 / SSH失败 / 配额健康 / Doctor 体检日志\n")
	b.WriteString("  " + keyHintStyle.Render("6 监控/GPU") + "   g 切换 GPU 状态与调度面板，p 弹窗应用用户 GPU 预设策略\n")
	b.WriteString("  " + keyHintStyle.Render("7 审计/高危") + "  x 查看高危敏感操作记录，a/s/h/d 切换审计/SSH/配额/Doctor\n")
	b.WriteString("  " + keyHintStyle.Render("8 运维/定时") + "  t 定时任务 / n 网络防火墙 / m 多主机 / b 备份策略 / a 动作清单\n")
	b.WriteString("  " + keyHintStyle.Render("9 报告/作业") + "  s 综合 / d 配额 / u 资源 / j 作业统计 / a 审计 / e 导出 Markdown\n")
	b.WriteString("  " + keyHintStyle.Render("鼠标交互") + "    支持点击左侧导航、顶部标签、用户行、格式/子标签及滚轮滚动\n")

	boxW := min(82, max(50, m.width-8))
	innerW := max(30, boxW-6)
	innerH := max(10, m.height-6)
	box := modalStyle.Copy().Width(boxW).Render(fitPanelLines(b.String(), innerW, innerH))
	return lipgloss.Place(max(40, m.width), max(20, m.height), lipgloss.Center, lipgloss.Center, box,
		lipgloss.WithWhitespaceChars(" "))
}

func nonEmpty(s, fallback string) string {
	if strings.TrimSpace(s) == "" {
		return fallback
	}
	return s
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func max(a, b int) int {
	if a > b {
		return a
	}
	return b
}

func (m model) contentWidth() int {
	if m.width >= 98 {
		return max(40, m.width-27)
	}
	return max(40, m.width-2)
}

func (m model) contentHeight() int {
	// header(2) + footer(2) + toast(1) = 5; compact tab bar adds 1
	reserved := 5
	if m.width < 98 {
		reserved = 6
	}
	return max(8, m.height-reserved)
}

func (m model) View() string {
	maxW := max(40, m.width)
	innerHeaderW := maxW - 2 // headerStyle has Padding(0, 1)
	headerLeft := badgeStyle.Render("USER-MANAGER") + "  " +
		titleStyle.Render(navLabels[int(m.activeView)])
	rightPlain := "主机: " + m.hostname + "   |   " + time.Now().Format("15:04:05")
	availRight := innerHeaderW - lipgloss.Width(headerLeft) - 2
	if m.loading {
		spinPrefix := m.spinner.View() + " 加载中…   "
		availPlain := max(8, availRight-lipgloss.Width(spinPrefix))
		headerRight := spinPrefix + mutedStyle.Render(truncateWidth(rightPlain, availPlain))
		gap := max(2, innerHeaderW-lipgloss.Width(headerLeft)-lipgloss.Width(headerRight))
		if lipgloss.Width(headerLeft)+gap+lipgloss.Width(headerRight) > innerHeaderW {
			headerRight = spinPrefix + mutedStyle.Render(truncateWidth(rightPlain, max(4, innerHeaderW-lipgloss.Width(headerLeft)-2-lipgloss.Width(spinPrefix))))
			gap = max(1, innerHeaderW-lipgloss.Width(headerLeft)-lipgloss.Width(headerRight))
		}
		_ = gap
	}
	var headerRight string
	if m.loading {
		spinPrefix := m.spinner.View() + " 加载中…   "
		availPlain := max(8, availRight-lipgloss.Width(spinPrefix))
		headerRight = spinPrefix + mutedStyle.Render(truncateWidth(rightPlain, availPlain))
	} else {
		headerRight = mutedStyle.Render(truncateWidth(rightPlain, max(8, availRight)))
	}

	gap := max(2, innerHeaderW-lipgloss.Width(headerLeft)-lipgloss.Width(headerRight))
	headerLine := headerLeft + strings.Repeat(" ", gap) + headerRight
	if lipgloss.Width(headerLine) > innerHeaderW {
		headerLine = truncateWidth(stripANSI(headerLine), innerHeaderW)
	}
	header := headerStyle.Copy().Width(maxW).Render(headerLine)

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
		bodyContent = m.renderViewportView("SMB 共享与账号管理", m.viewport.View(), cw, ch, mutedStyle.Render("↑/↓ 滚动  r 刷新"))
	case viewMonitor:
		autoLabel := okStyle.Render("自动刷新:开(t)")
		if !m.autoMonitor {
			autoLabel = warnStyle.Render("自动刷新:关(t)")
		}
		modeLabel := tabActiveStyle.Render("[g] 系统监控")
		if m.monitorGPU {
			modeLabel = tabActiveStyle.Render("[g] GPU与预设调度")
		}
		bodyContent = m.renderViewportView("系统实时监控与 GPU 调度", m.viewport.View(), cw, ch, modeLabel+"  "+autoLabel+"  "+mutedStyle.Render("p 应用GPU策略  r 刷新"))
	case viewLogs:
		bodyContent = m.renderViewportView("审计与诊断", m.viewport.View(), cw, ch, m.renderLogTabsHeader())
	case viewActions:
		bodyContent = m.renderViewportView("运维中心", m.viewport.View(), cw, ch, m.renderOpsTabsHeader())
	case viewReports:
		bodyContent = m.renderViewportView("运维巡检报告", m.viewport.View(), cw, ch, m.renderReportTabsHeader())
	}

	var mainArea string
	if m.width >= 98 {
		var side strings.Builder
		side.WriteString(sectionTitleStyle.Render("导航视图") + "\n\n")
		for i, lbl := range navLabels {
			if viewID(i) == m.activeView {
				side.WriteString(navActiveStyle.Copy().Width(19).Render(lbl) + "\n")
			} else {
				side.WriteString(navItemStyle.Copy().Width(19).Render(lbl) + "\n")
			}
		}
		side.WriteString("\n" + mutedStyle.Render("Tab / 1-9 切换") + "\n")
		side.WriteString(mutedStyle.Render("? 快捷键帮助") + "\n")
		side.WriteString(mutedStyle.Render("c 经典交互菜单") + "\n")
		side.WriteString(mutedStyle.Render("Q 退出 TUI"))
		sidebar := sidebarStyle.Copy().Width(22).Height(max(10, ch-2)).Render(side.String())
		mainArea = lipgloss.JoinHorizontal(lipgloss.Top, sidebar, " ", bodyContent)
	} else {
		var tabs []string
		for i, lbl := range navCompactLabels {
			if viewID(i) == m.activeView {
				tabs = append(tabs, tabActiveStyle.Render(lbl))
			} else {
				tabs = append(tabs, tabItemStyle.Render(lbl))
			}
		}
		tabBar := lipgloss.JoinHorizontal(lipgloss.Left, tabs...)
		if lipgloss.Width(tabBar) > m.width {
			tabBar = truncateWidth(stripANSI(tabBar), m.width)
		}
		mainArea = lipgloss.JoinVertical(lipgloss.Left, tabBar, bodyContent)
	}

	toastBar := ""
	if m.toast != "" {
		if m.toastErr {
			toastBar = "\n" + dangerStyle.Render(" ✖ "+truncateWidth(m.toast, max(30, m.width-6)))
		} else {
			toastBar = "\n" + okStyle.Render(" ✔ "+truncateWidth(m.toast, max(30, m.width-6)))
		}
	}

	footerText := keyHintStyle.Render("1-9") + " 切页  " +
		keyHintStyle.Render("Tab") + " 下一视图  " +
		keyHintStyle.Render("r") + " 刷新  " +
		keyHintStyle.Render("?") + " 帮助  " +
		keyHintStyle.Render("c") + " 经典CLI  " +
		keyHintStyle.Render("Q/Ctrl+C") + " 退出"
	if lipgloss.Width(footerText) > maxW-2 {
		footerText = truncateWidth(stripANSI(footerText), maxW-2)
	}
	footer := footerStyle.Copy().Width(maxW).Render(footerText)

	screen := lipgloss.JoinVertical(lipgloss.Left, header, mainArea+toastBar, footer)
	if m.showHelp {
		return m.renderHelpOverlay()
	}
	if m.modal != modalNone {
		return m.renderModalOverlay()
	}
	return screen
}

func (m model) renderModalOverlay() string {
	boxW := min(68, max(44, m.width-10))
	innerW := max(30, boxW-6)
	var b strings.Builder
	b.WriteString(titleStyle.Render(truncateWidth(m.modalTitle, innerW)) + "\n")
	if m.modalHint != "" {
		b.WriteString(mutedStyle.Render(truncateWidth(m.modalHint, innerW)) + "\n")
	}
	if m.modalErr != "" {
		b.WriteString("\n" + modalErrorStyle.Render(truncateWidth("✖ "+m.modalErr, innerW)) + "\n")
	}
	b.WriteString("\n")
	hasSecret := false
	for _, in := range m.inputs {
		if in.EchoMode == textinput.EchoPassword {
			hasSecret = true
			if m.revealSecret {
				in.EchoMode = textinput.EchoNormal
			}
		}
		line := in.View()
		if lipgloss.Width(line) > innerW {
			line = truncateWidth(stripANSI(line), innerW)
		}
		b.WriteString(line + "\n")
	}
	if hasSecret {
		b.WriteString(mutedStyle.Render("Ctrl+G 随机生成 · Ctrl+E 显示/隐藏") + "\n")
	}
	b.WriteString("\n" + mutedStyle.Render(truncateWidth("[Enter] 确认   [Tab] 切换   [Esc] 取消", innerW)))
	box := modalStyle.Copy().Width(boxW).Render(b.String())
	return lipgloss.Place(max(40, m.width), max(20, m.height), lipgloss.Center, lipgloss.Center, box,
		lipgloss.WithWhitespaceChars(" "))
}
