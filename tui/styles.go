package main

import (
	"fmt"
	"regexp"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/mattn/go-runewidth"
)

func init() {
	// Prevent EastAsianWidth=true on CJK locales from counting box-drawing
	// characters (│, ─, ╭, ╮, ●, etc.) as 2 cells instead of 1.
	runewidth.DefaultCondition.EastAsianWidth = false
}

type themePalette struct {
	accent    lipgloss.Color
	accentDim lipgloss.Color
	secondary lipgloss.Color
	teal      lipgloss.Color
	info      lipgloss.Color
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
	accent:    lipgloss.Color("#38BDF8"), // sky cyan
	accentDim: lipgloss.Color("#0284C7"),
	secondary: lipgloss.Color("#A78BFA"), // soft violet
	teal:      lipgloss.Color("#2DD4BF"), // crisp teal
	info:      lipgloss.Color("#60A5FA"), // cornflower blue
	ok:        lipgloss.Color("#34D399"), // emerald
	warn:      lipgloss.Color("#FBBF24"), // amber gold
	danger:    lipgloss.Color("#FB7185"), // coral rose
	text:      lipgloss.Color("#F1F5F9"), // crisp white
	muted:     lipgloss.Color("#94A3B8"), // slate
	border:    lipgloss.Color("#334155"), // dark slate border
	surface:   lipgloss.Color("#0F172A"), // deep navy
	selected:  lipgloss.Color("#1E293B"), // elevated slate
}

var (
	headerStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.text).
			Background(palette.surface).
			Padding(0, 1).
			BorderStyle(lipgloss.NormalBorder()).
			BorderBottom(true).
			BorderForeground(palette.accentDim)

	badgeStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(lipgloss.Color("#0B1120")).
			Background(palette.secondary).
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

	modalErrorStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.danger).
			Padding(0, 1)

	titleStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.accent)

	sectionTitleStyle = lipgloss.NewStyle().
				Bold(true).
				Foreground(palette.secondary)

	tealStyle = lipgloss.NewStyle().
			Bold(true).
			Foreground(palette.teal)

	infoStyle = lipgloss.NewStyle().
			Foreground(palette.info)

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
			Background(palette.teal).
			Padding(0, 1)

	tabItemStyle = lipgloss.NewStyle().
			Foreground(palette.muted).
			Background(palette.selected).
			Padding(0, 1)

	keyHintStyle = lipgloss.NewStyle().
			Foreground(palette.warn).
			Bold(true)

	footerStyle = lipgloss.NewStyle().
			Foreground(palette.muted).
			BorderStyle(lipgloss.NormalBorder()).
			BorderTop(true).
			BorderForeground(palette.border).
			Padding(0, 1)
)

var ansiCSIRe = regexp.MustCompile(`\x1b\[[0-9;]*[A-Za-z]`)

func stripANSI(s string) string {
	return ansiCSIRe.ReplaceAllString(s, "")
}

func renderStatusPill(status string) string {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "ok", "active", "pass", "allowed", "enabled":
		return okStyle.Render("● " + status)
	case "warn", "warning", "watching":
		return warnStyle.Render("▲ " + status)
	case "fail", "banned", "disabled", "error", "denied":
		return dangerStyle.Render("✖ " + status)
	default:
		return infoStyle.Render("• " + status)
	}
}

func renderProgressBar(pct float64, width int) string {
	if width < 6 {
		width = 6
	}
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	filled := int(pct/100.0*float64(width) + 0.5)
	if filled > width {
		filled = width
	}
	barFill := strings.Repeat("█", filled)
	barEmpty := strings.Repeat("░", width-filled)
	var style lipgloss.Style
	switch {
	case pct >= 90:
		style = dangerStyle
	case pct >= 70:
		style = warnStyle
	default:
		style = okStyle
	}
	return fmt.Sprintf("%s%s %3.0f%%", style.Render(barFill), mutedStyle.Render(barEmpty), pct)
}

// truncateWidth truncates s to fit within maxWidth terminal cells (CJK-aware).
func truncateWidth(s string, maxWidth int) string {
	if maxWidth <= 0 {
		return ""
	}
	if runewidth.StringWidth(s) <= maxWidth {
		return s
	}
	if maxWidth == 1 {
		return "…"
	}
	return runewidth.Truncate(s, maxWidth, "…")
}

// padRightWidth pads or truncates s to an exact terminal cell width (CJK-aware).
func padRightWidth(s string, width int) string {
	if width <= 0 {
		return ""
	}
	t := truncateWidth(s, width)
	w := runewidth.StringWidth(t)
	if w < width {
		return t + strings.Repeat(" ", width-w)
	}
	return t
}

// padLeftWidth left-pads s to an exact terminal cell width (CJK-aware).
func padLeftWidth(s string, width int) string {
	if width <= 0 {
		return ""
	}
	t := truncateWidth(s, width)
	w := runewidth.StringWidth(t)
	if w < width {
		return strings.Repeat(" ", width-w) + t
	}
	return t
}

// fitPanelLines clamps every line to innerW visual cells and caps total lines to innerH
// so nested CLI output can never overflow panel borders or push the header off-screen.
func fitPanelLines(raw string, innerW, innerH int) string {
	if innerW < 8 {
		innerW = 8
	}
	if innerH < 1 {
		innerH = 1
	}
	lines := strings.Split(strings.TrimRight(raw, "\n"), "\n")
	out := make([]string, 0, min(len(lines), innerH))
	for i, ln := range lines {
		if i >= innerH {
			if len(out) > 0 {
				out[len(out)-1] = mutedStyle.Render(fmt.Sprintf("… (+%d 行)", len(lines)-innerH+1))
			}
			break
		}
		if lipgloss.Width(ln) > innerW {
			ln = truncateWidth(stripANSI(ln), innerW)
		}
		out = append(out, ln)
	}
	return strings.Join(out, "\n")
}

// cleanAndColorizeOutput removes noisy ASCII divider bars from legacy CLI scripts
// and applies harmonious multi-color highlighting for TUI readability.
func cleanAndColorizeOutput(raw string) string {
	raw = stripANSI(raw)
	lines := strings.Split(raw, "\n")
	out := make([]string, 0, len(lines))
	for _, ln := range lines {
		trimmed := strings.TrimSpace(ln)
		// Drop redundant legacy CLI divider lines (e.g., "────────")
		if len(trimmed) >= 12 && strings.Trim(trimmed, "─━=-") == "" {
			continue
		}
		switch {
		case strings.HasPrefix(trimmed, "# "):
			out = append(out, titleStyle.Render(ln))
		case strings.HasPrefix(trimmed, "## ") || (strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]")):
			out = append(out, sectionTitleStyle.Render(ln))
		case strings.HasPrefix(trimmed, "=== ") && strings.HasSuffix(trimmed, " ==="):
			out = append(out, sectionTitleStyle.Render(ln))
		case strings.Contains(trimmed, "✖") || strings.Contains(trimmed, "FAIL") || strings.Contains(trimmed, "错误:") || strings.Contains(trimmed, "banned"):
			out = append(out, dangerStyle.Render(ln))
		case strings.Contains(trimmed, "▲") || strings.Contains(trimmed, "WARN") || strings.Contains(trimmed, "警告"):
			out = append(out, warnStyle.Render(ln))
		case strings.Contains(trimmed, "●") || strings.Contains(trimmed, "PASS") || strings.Contains(trimmed, "✔") || strings.Contains(trimmed, "active"):
			out = append(out, okStyle.Render(ln))
		default:
			out = append(out, ln)
		}
	}
	return strings.Join(out, "\n")
}
