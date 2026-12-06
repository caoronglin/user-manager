package main

import (
	"fmt"
	"strings"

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
		for i, c := range m.doctor.Checks {
			if i >= maxItems {
				left.WriteString(mutedStyle.Render(fmt.Sprintf("  … 其余 %d 项可在[审计与日志 -> Doctor]查看", len(m.doctor.Checks)-maxItems)))
				break
			}
			left.WriteString(fmt.Sprintf("  %s %-18s %s\n",
				renderStatusPill(c.Status),
				truncateRunes(c.Check, 18),
				truncateRunes(c.Detail, max(12, w/2-26)),
			))
		}
	} else {
		left.WriteString(mutedStyle.Render(nonEmpty(m.doctorRaw, "正在采集系统健康指标...")))
	}

	var right strings.Builder
	right.WriteString(sectionTitleStyle.Render("快速运维总览") + "\n")
	right.WriteString(fmt.Sprintf("  托管用户数: %s\n", okStyle.Render(fmt.Sprintf("%d", len(m.users)))))
	right.WriteString(fmt.Sprintf("  备份默认格式: %s (.tar.zst / squashfs / cram / xz)\n", titleStyle.Render(m.backupFormats[m.backupFmtIdx])))
	right.WriteString(fmt.Sprintf("  SSH 防爆破: %s\n", nonEmpty(m.sshSnap.PolicyLine, "阈值=3次/300s, 封禁=300s (已失败3次，该IP将被封禁5分钟)")))
	right.WriteString("\n" + sectionTitleStyle.Render("常用快捷键") + "\n")
	right.WriteString("  " + keyHintStyle.Render("n") + " 新建托管用户      " + keyHintStyle.Render("b") + " 执行高压缩备份\n")
	right.WriteString("  " + keyHintStyle.Render("s") + " 部署SSH 3次封禁   " + keyHintStyle.Render("c") + " 打开经典交互菜单\n")
	right.WriteString("  " + keyHintStyle.Render("r") + " 刷新全部数据      " + keyHintStyle.Render("1-8") + " 切换功能视图\n\n")
	right.WriteString(sectionTitleStyle.Render("主机实时指标") + "\n")
	right.WriteString(mutedStyle.Render("  " + nonEmpty(m.procSummary, "读取中...")))

	if w >= 100 {
		colW := (w - 4) / 2
		lBox := panelStyle.Width(colW).Height(max(10, h-2)).Render(left.String())
		rBox := panelStyle.Width(w - colW - 3).Height(max(10, h-2)).Render(right.String())
		return lipgloss.JoinHorizontal(lipgloss.Top, lBox, " ", rBox)
	}
	return panelStyle.Width(w).Render(right.String() + "\n\n" + left.String())
}

func (m model) renderUsersView(w, h int) string {
	filtered := m.filteredUsers()
	var list strings.Builder

	filterLabel := "全部"
	if m.userFilter != "" {
		filterLabel = "筛选: " + m.userFilter
	}
	list.WriteString(fmt.Sprintf("%s  %s\n",
		sectionTitleStyle.Render(fmt.Sprintf("托管用户列表 (%d)", len(filtered))),
		mutedStyle.Render("["+filterLabel+" | / 搜索]"),
	))
	list.WriteString(mutedStyle.Render(fmt.Sprintf("  %-14s %-7s %-10s %s", "用户名", "UID", "状态", "主目录")) + "\n")
	list.WriteString(mutedStyle.Render(strings.Repeat("─", max(20, min(w-4, 62)))) + "\n")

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
			cursor := "  "
			rowText := fmt.Sprintf("%-14s %-7s %-10s %s",
				truncateRunes(u.Username, 14), u.UID, u.Status, truncateRunes(u.Home, 24))
			if i == m.userCursor {
				cursor = "▸ "
				list.WriteString(navActiveStyle.Render(cursor+rowText) + "\n")
			} else {
				list.WriteString("  " + rowText + "\n")
			}
		}
	}

	var detail strings.Builder
	detail.WriteString(sectionTitleStyle.Render("选中用户详情与运维操作") + "\n")
	if u, ok := m.selectedUser(); ok {
		detail.WriteString(fmt.Sprintf("  用户: %s  (%s)\n", titleStyle.Render(u.Username), renderStatusPill(u.Status)))
		detail.WriteString(fmt.Sprintf("  UID:  %s   Shell: %s\n", u.UID, u.Shell))
		detail.WriteString(fmt.Sprintf("  目录: %s\n", u.Home))
		detail.WriteString(fmt.Sprintf("  用户组: %s\n\n", u.Groups))
		if m.userInfo != "" {
			detail.WriteString(mutedStyle.Render(m.userInfo) + "\n")
		}
		detail.WriteString("\n" + sectionTitleStyle.Render("操作键位") + "\n")
		detail.WriteString("  " + keyHintStyle.Render("n") + " 新建  " +
			keyHintStyle.Render("p") + " 改密码  " +
			keyHintStyle.Render("q") + " 改配额  " +
			keyHintStyle.Render("l") + " CPU/内存限制\n")
		detail.WriteString("  " + keyHintStyle.Render("x") + " 停用/恢复账号  " +
			keyHintStyle.Render("b") + " 立即备份  " +
			keyHintStyle.Render("D") + " 安全删除\n")
	} else {
		detail.WriteString(mutedStyle.Render("  请使用 ↑/↓ 选择用户，或按 n 创建新用户。\n"))
	}

	if w >= 104 {
		leftW := (w * 54) / 100
		rightW := w - leftW - 3
		return lipgloss.JoinHorizontal(lipgloss.Top,
			panelStyle.Width(leftW).Height(max(12, h-2)).Render(list.String()),
			" ",
			panelStyle.Width(rightW).Height(max(12, h-2)).Render(detail.String()),
		)
	}
	return panelStyle.Width(w).Render(list.String() + "\n" + detail.String())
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
	out.WriteString("\n  说明: 默认 zstd (.tar.zst)；支持 squashfs (.sqfs) / cram (.cramfs) / xz (.tar.xz) / rsync\n\n")
	out.WriteString("  快捷键: " +
		keyHintStyle.Render("f") + " 切换压缩格式   " +
		keyHintStyle.Render("b") + " 立即备份当前/指定用户   " +
		keyHintStyle.Render("v") + " 校验全部SHA256完整性   " +
		keyHintStyle.Render("r") + " 刷新列表\n\n")

	var left strings.Builder
	left.WriteString(sectionTitleStyle.Render("已备份用户与定时计划") + "\n")
	left.WriteString(nonEmpty(m.backupList, "暂无备份用户记录") + "\n\n")
	left.WriteString(sectionTitleStyle.Render("定时备份计划") + "\n")
	left.WriteString(mutedStyle.Render(nonEmpty(m.backupSched, "无定时任务")))

	var right strings.Builder
	uname := ""
	if u, ok := m.selectedUser(); ok {
		uname = u.Username
	}
	right.WriteString(sectionTitleStyle.Render("用户备份快照详情 "+nonEmpty(uname, "")) + "\n")
	right.WriteString(nonEmpty(m.backupUserDetail, "在[用户管理]选择用户或按 b 指定用户备份后在此查看详情。"))

	topBox := panelStyle.Width(w).Render(out.String())
	if w >= 100 {
		colW := (w - 3) / 2
		cols := lipgloss.JoinHorizontal(lipgloss.Top,
			panelStyle.Width(colW).Height(max(8, h-11)).Render(left.String()),
			" ",
			panelStyle.Width(w-colW-2).Height(max(8, h-11)).Render(right.String()),
		)
		return lipgloss.JoinVertical(lipgloss.Left, topBox, cols)
	}
	return lipgloss.JoinVertical(lipgloss.Left, topBox, panelStyle.Width(w).Render(left.String()+"\n\n"+right.String()))
}

func (m model) renderSSHView(w, h int) string {
	var top strings.Builder
	top.WriteString(sectionTitleStyle.Render("SSH 登录前警告与 3 次密码失败封禁 5 分钟守卫") + "\n\n")
	top.WriteString("  " + keyHintStyle.Render("策略:") + " " + nonEmpty(m.sshSnap.PolicyLine, "阈值=3次/300s, 封禁=300s") + "\n")
	top.WriteString("  " + keyHintStyle.Render("封禁报错:") + " " + dangerStyle.Render("已失败3次，该IP将被封禁5分钟") + "\n")
	top.WriteString("  " + keyHintStyle.Render("登录前提示:") + " OpenSSH Banner + MaxAuthTries 3 + PAM/Fail2ban 联动\n\n")
	top.WriteString("  快捷键: " +
		keyHintStyle.Render("p") + " 一键写入登录前警告与3次封禁策略   " +
		keyHintStyle.Render("t") + " 模拟/记录IP失败   " +
		keyHintStyle.Render("k") + " 检查IP状态   " +
		keyHintStyle.Render("u") + " 解封IP   " +
		keyHintStyle.Render("r") + " 刷新\n")

	var left strings.Builder
	left.WriteString(sectionTitleStyle.Render("当前追踪 / 封禁 IP") + "\n")
	if len(m.sshSnap.Entries) == 0 {
		left.WriteString(okStyle.Render("  当前无被封禁或观察中的 IP") + "\n")
	} else {
		for _, e := range m.sshSnap.Entries {
			left.WriteString(fmt.Sprintf("  %s %-18s %s\n", renderStatusPill(e.State), e.IP, e.Detail))
		}
	}
	left.WriteString("\n" + sectionTitleStyle.Render("sshd 基线摘要") + "\n")
	left.WriteString(mutedStyle.Render(nonEmpty(m.sshSnap.SummaryText, "无摘要")))

	var right strings.Builder
	right.WriteString(sectionTitleStyle.Render("最近 SSH 认证失败记录") + "\n")
	right.WriteString(mutedStyle.Render(nonEmpty(m.sshSnap.FailuresRaw, "暂无最近认证失败日志")))

	topBox := panelStyle.Width(w).Render(top.String())
	if w >= 100 {
		colW := (w - 3) / 2
		cols := lipgloss.JoinHorizontal(lipgloss.Top,
			panelStyle.Width(colW).Height(max(8, h-10)).Render(left.String()),
			" ",
			panelStyle.Width(w-colW-2).Height(max(8, h-10)).Render(right.String()),
		)
		return lipgloss.JoinVertical(lipgloss.Left, topBox, cols)
	}
	return lipgloss.JoinVertical(lipgloss.Left, topBox, panelStyle.Width(w).Render(left.String()+"\n\n"+right.String()))
}

func (m model) renderViewportView(title string, vpContent string, w, h int, hint string) string {
	var b strings.Builder
	b.WriteString(sectionTitleStyle.Render(title))
	if hint != "" {
		b.WriteString("   " + mutedStyle.Render(hint))
	}
	b.WriteString("\n" + mutedStyle.Render(strings.Repeat("─", max(20, w-4))) + "\n")
	m.viewport.Width = max(40, w-4)
	m.viewport.Height = max(6, h-5)
	b.WriteString(vpContent)
	return panelStyle.Width(w).Height(max(10, h-1)).Render(b.String())
}

func nonEmpty(s, fallback string) string {
	if strings.TrimSpace(s) == "" {
		return fallback
	}
	return s
}

func truncateRunes(s string, maxLen int) string {
	if maxLen <= 0 {
		return ""
	}
	r := []rune(s)
	if len(r) <= maxLen {
		return s
	}
	if maxLen <= 1 {
		return "…"
	}
	return string(r[:maxLen-1]) + "…"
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
