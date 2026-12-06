package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// Executor abstracts shell script invocation so the TUI can be thoroughly unit-tested offline.
type Executor interface {
	Run(args ...string) (stdout string, stderr string, err error)
	RunWithStdin(stdin string, args ...string) (stdout string, stderr string, err error)
}

type OSExecutor struct {
	ProjectRoot string
}

func resolveProjectRoot() string {
	if env := strings.TrimSpace(os.Getenv("UM_PROJECT_ROOT")); env != "" {
		return env
	}
	if cwd, err := os.Getwd(); err == nil {
		if _, err := os.Stat(filepath.Join(cwd, "scripts", "rl.sh")); err == nil {
			return cwd
		}
		parent := filepath.Dir(cwd)
		if _, err := os.Stat(filepath.Join(parent, "scripts", "rl.sh")); err == nil {
			return parent
		}
	}
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		for i := 0; i < 4; i++ {
			if _, err := os.Stat(filepath.Join(dir, "scripts", "rl.sh")); err == nil {
				return dir
			}
			dir = filepath.Dir(dir)
		}
	}
	return "."
}

func (e OSExecutor) Run(args ...string) (string, string, error) {
	return e.RunWithStdin("", args...)
}

func (e OSExecutor) RunWithStdin(stdin string, args ...string) (string, string, error) {
	if len(args) == 0 {
		return "", "", errors.New("no script specified")
	}
	cmd := exec.Command("bash", args...)
	cmd.Dir = e.ProjectRoot
	cmd.Env = append(os.Environ(),
		"TERM=dumb",
		"SUDO_NONINTERACTIVE=1",
		"NO_COLOR=1",
	)
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf
	err := cmd.Run()
	return outBuf.String(), errBuf.String(), err
}

type ManagedUser struct {
	Username string
	UID      string
	Home     string
	Shell    string
	Status   string
	Groups   string
}

type DoctorSummary struct {
	Pass int `json:"pass"`
	Warn int `json:"warn"`
	Fail int `json:"fail"`
}

type DoctorCheck struct {
	Status string `json:"status"`
	Check  string `json:"check"`
	Detail string `json:"detail"`
}

type DoctorReport struct {
	Summary DoctorSummary `json:"summary"`
	Checks  []DoctorCheck `json:"checks"`
}

type SSHGuardEntry struct {
	State   string
	IP      string
	Detail  string
	Message string
}

type SSHSnapshot struct {
	PolicyLine  string
	Entries     []SSHGuardEntry
	SummaryText string
	FailuresRaw string
}

type Backend struct {
	Root string
	Exec Executor
}

func NewBackend(root string) *Backend {
	return &Backend{
		Root: root,
		Exec: OSExecutor{ProjectRoot: root},
	}
}

func (b *Backend) ScriptPath(rel string) string {
	return filepath.Join(b.Root, rel)
}

func (b *Backend) LoadDoctor() (DoctorReport, string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-doctor.sh"), "--json")
	if strings.TrimSpace(stdout) != "" {
		var rep DoctorReport
		if jerr := json.Unmarshal([]byte(stdout), &rep); jerr == nil {
			return rep, "", err
		}
	}
	txt, txtErrStderr, txtErr := b.Exec.Run(b.ScriptPath("scripts/rl-doctor.sh"))
	if txtErr != nil && strings.TrimSpace(txt) == "" {
		return DoctorReport{}, strings.TrimSpace(stderr + "\n" + txtErrStderr), txtErr
	}
	return DoctorReport{}, txt, nil
}

func (b *Backend) LoadUsers() ([]ManagedUser, error) {
	stdout, _, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-list.sh"), "--plain")
	if err != nil && strings.TrimSpace(stdout) == "" {
		return nil, err
	}
	var users []ManagedUser
	for _, line := range strings.Split(strings.TrimSpace(stdout), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		parts := strings.Split(line, "\t")
		for len(parts) < 6 {
			parts = append(parts, "-")
		}
		users = append(users, ManagedUser{
			Username: parts[0],
			UID:      parts[1],
			Home:     parts[2],
			Shell:    parts[3],
			Status:   parts[4],
			Groups:   parts[5],
		})
	}
	return users, nil
}

func (b *Backend) LoadUserInfo(username string) string {
	if strings.TrimSpace(username) == "" {
		return ""
	}
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-user-manage.sh"), "info", username)
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadOverview() string {
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-system-overview.sh"))
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadBackupList() string {
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--list")
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadBackupUserStatus(username string) string {
	if strings.TrimSpace(username) == "" {
		return "请选择或输入用户名后查看备份历史。"
	}
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--status", username)
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadBackupSchedules() string {
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--schedules")
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadSSHSnapshot() SSHSnapshot {
	statusOut, statusErr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "status")
	sumOut, sumErr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "summary")
	failOut, failErr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "failures", "15")

	snap := SSHSnapshot{
		SummaryText: combineOut(sumOut, sumErr),
		FailuresRaw: combineOut(failOut, failErr),
	}
	lines := strings.Split(combineOut(statusOut, statusErr), "\n")
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "SSH 防爆破") {
			snap.PolicyLine = line
			continue
		}
		if strings.HasPrefix(line, "BANNED ") || strings.HasPrefix(line, "WATCHING ") {
			fields := strings.Fields(line)
			entry := SSHGuardEntry{State: fields[0]}
			for _, f := range fields[1:] {
				if strings.HasPrefix(f, "ip=") {
					entry.IP = strings.TrimPrefix(f, "ip=")
				} else {
					if entry.Detail != "" {
						entry.Detail += " "
					}
					entry.Detail += f
				}
			}
			snap.Entries = append(snap.Entries, entry)
		} else {
			if snap.PolicyLine == "" {
				snap.PolicyLine = line
			}
		}
	}
	return snap
}

func (b *Backend) LoadSMBStatus() string {
	s1, e1, _ := b.Exec.Run(b.ScriptPath("scripts/rl-smb-manage.sh"), "status")
	s2, e2, _ := b.Exec.Run(b.ScriptPath("scripts/rl-smb-manage.sh"), "shares")
	s3, e3, _ := b.Exec.Run(b.ScriptPath("scripts/rl-smb-manage.sh"), "list")
	return fmt.Sprintf("[SMB 服务]\n%s\n\n[共享目录]\n%s\n\n[SMB 账号]\n%s",
		combineOut(s1, e1), combineOut(s2, e2), combineOut(s3, e3))
}

func (b *Backend) LoadLogs(tab int) string {
	switch tab {
	case 0:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-audit-query.sh"), "--lines", "80")
		return combineOut(s, e)
	case 1:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "failures", "40")
		return combineOut(s, e)
	case 2:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-action-list.sh"))
		return combineOut(s, e)
	default:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-doctor.sh"))
		return combineOut(s, e)
	}
}

func (b *Backend) LoadActions() string {
	s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-action-list.sh"))
	return combineOut(s, e)
}

func (b *Backend) RunBackup(username, format string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--format", format, username)
	return combineOut(stdout, stderr), err
}

func (b *Backend) VerifyBackups(username string) (string, error) {
	args := []string{b.ScriptPath("scripts/rl-backup-run.sh"), "--verify"}
	if strings.TrimSpace(username) != "" {
		args = append(args, username)
	}
	stdout, stderr, err := b.Exec.Run(args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHRecordFailure(ip string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "record-failure", ip)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHCheckIP(ip string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "check", ip)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHUnbanIP(ip string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "unban", ip)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHConfigurePolicy() (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "configure-policy")
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserDisable(username, reason string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-manage.sh"), "disable", username, "--reason", reason)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserEnable(username string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-manage.sh"), "enable", username)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserSetPassword(username, newPass string) (string, error) {
	stdout, stderr, err := b.Exec.RunWithStdin(newPass+"\n", b.ScriptPath("scripts/rl-user-manage.sh"), "passwd", username)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserCreate(username, password, homeDir string, miniforge bool) (string, error) {
	args := []string{b.ScriptPath("scripts/rl-user-create.sh"), username, password, homeDir}
	if miniforge {
		args = append(args, "--miniforge")
	}
	stdout, stderr, err := b.Exec.Run(args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserDelete(username string, backupFirst bool) (string, error) {
	args := []string{b.ScriptPath("scripts/rl-user-manage.sh"), "delete", username, "--yes"}
	if backupFirst {
		args = append(args, "--backup")
	}
	stdout, stderr, err := b.Exec.Run(args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserSetQuota(username, quota string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-quota.sh"), "--set", username, quota)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserSetResource(username, cpu, mem string) (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-resource.sh"), "--set", username, cpu, mem)
	return combineOut(stdout, stderr), err
}

func combineOut(stdout, stderr string) string {
	s1 := strings.TrimSpace(stdout)
	s2 := strings.TrimSpace(stderr)
	switch {
	case s1 != "" && s2 != "":
		return s1 + "\n" + s2
	case s1 != "":
		return s1
	default:
		return s2
	}
}

func readProcSummary() string {
	var parts []string
	if loadRaw, err := os.ReadFile("/proc/loadavg"); err == nil {
		fields := strings.Fields(string(loadRaw))
		if len(fields) >= 3 {
			parts = append(parts, fmt.Sprintf("负载 Load: %s %s %s", fields[0], fields[1], fields[2]))
		}
	}
	if memRaw, err := os.ReadFile("/proc/meminfo"); err == nil {
		var totalKB, availKB int64
		for _, line := range strings.Split(string(memRaw), "\n") {
			if strings.HasPrefix(line, "MemTotal:") {
				_, _ = fmt.Sscanf(line, "MemTotal: %d kB", &totalKB)
			} else if strings.HasPrefix(line, "MemAvailable:") {
				_, _ = fmt.Sscanf(line, "MemAvailable: %d kB", &availKB)
			}
		}
		if totalKB > 0 {
			usedKB := totalKB - availKB
			pct := float64(usedKB) * 100 / float64(totalKB)
			parts = append(parts, fmt.Sprintf("内存 Mem: %.1f / %.1f GiB (%.0f%%)",
				float64(usedKB)/1048576.0, float64(totalKB)/1048576.0, pct))
		}
	}
	if uptimeRaw, err := os.ReadFile("/proc/uptime"); err == nil {
		var secs float64
		_, _ = fmt.Sscanf(string(uptimeRaw), "%f", &secs)
		dur := time.Duration(secs) * time.Second
		days := int(dur.Hours()) / 24
		hrs := int(dur.Hours()) % 24
		mins := int(dur.Minutes()) % 60
		parts = append(parts, fmt.Sprintf("运行时长 Uptime: %dd %dh %dm", days, hrs, mins))
	}
	return strings.Join(parts, "   |   ")
}
