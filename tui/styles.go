package main

import (
	"strings"

	"github.com/charmbracelet/lipgloss"
)

type themePalette struct {
	accent    lipgloss.Color
	accentDim lipgloss.Color
	ok        lipgloss.Color
	warn      lipgloss.Color
	danger    lipgloss.Color
	text      lipgloss.Color
	muted     lipgloss.Color
	border    lipgloss.Color
	surface   lipgloss.Color
	selected  lipgloss.Color
}

var palette = themePalette{
	accent:    lipgloss.Color("#38BDF8"), // crisp sky cyan
	accentDim: lipgloss.Color("#0284C7"),
	ok:        lipgloss.Color("#34D399"), // emerald
	warn:      lipgloss.Color("#FBBF24"), // amber
	danger:    lipgloss.Color("#FB7185"), // rose
	text:      lipgloss.Color("#F8FAFC"),
	muted:     lipgloss.Color("#94A3B8"),
	border:    lipgloss.Color("#334155"),
	surface:   lipgloss.Color("#0F172A"),
	selected:  lipgloss.Color("#1E293B"),
}

var (
	headerStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.text).
			Background(lipgloss.Color("#0F172A")).
			Padding(0, 1).
			BorderStyle(lipgloss.NormalBorder()).
			BorderBottom(true).
			BorderForeground(palette.border)

	badgeStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(lipgloss.Color("#0B1120")).
			Background(palette.accent).
			Padding(0, 1)

	sidebarStyle = lipgloss.NewStyle().
			Border(lipgloss.RoundedBorder()).
			BorderForeground(palette.border).
			Padding(0, 1)

	panelStyle = lipgloss.NewStyle().
			Border(lipgloss.RoundedBorder()).
			BorderForeground(palette.border).
			Padding(0, 1)

	modalStyle = lipgloss.NewStyle().
			Border(lipgloss.DoubleBorder()).
			BorderForeground(palette.accent).
			Background(lipgloss.Color("#0B1120")).
			Padding(1, 2)

	titleStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.accent)

	sectionTitleStyle = lipgloss.NewStyle().
				Bold(true).
				Foreground(palette.text)

	mutedStyle = lipgloss.NewStyle().
			Foreground(palette.muted)

	okStyle = lipgloss.NewStyle().
		Bold(true).
		Foreground(palette.ok)

	warnStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.warn)

	dangerStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.danger)

	navActiveStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.accent).
			Background(palette.selected).
			Padding(0, 1)

	navItemStyle = lipgloss.NewStyle().
			Foreground(palette.text).
			Padding(0, 1)

	tabActiveStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(lipgloss.Color("#0B1120")).
			Background(palette.accent).
			Padding(0, 1)

	tabItemStyle = lipgloss.NewStyle().
			Foreground(palette.muted).
			Background(palette.selected).
			Padding(0, 1)

	keyHintStyle = lipgloss.NewStyle().
			Foreground(palette.accent).
			Bold(true)

	footerStyle = lipgloss.NewStyle().
			Foreground(palette.muted).
			BorderStyle(lipgloss.NormalBorder()).
			BorderTop(true).
			BorderForeground(palette.border).
			Padding(0, 1)
)

func renderStatusPill(status string) string {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "ok", "active", "pass", "allowed", "enabled":
		return okStyle.Render("● " + status)
	case "warn", "warning", "watching":
		return warnStyle.Render("▲ " + status)
	case "fail", "banned", "disabled", "error", "denied":
		return dangerStyle.Render("✖ " + status)
	default:
		return mutedStyle.Render("• " + status)
	}
}
