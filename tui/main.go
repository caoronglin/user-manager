package main

import (
	"fmt"
	"os"

	tea "github.com/charmbracelet/bubbletea"
)

func main() {
	root := resolveProjectRoot()
	backend := NewBackend(root)
	m := newInitialModel(backend)
	p := tea.NewProgram(m, tea.WithAltScreen(), tea.WithMouseCellMotion())
	if _, err := p.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "Bubble Tea TUI 启动失败: %v\n", err)
		os.Exit(1)
	}
}
