package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

const (
	defaultCommandTimeout = 30 * time.Second
	longCommandTimeout    = 10 * time.Minute
)

var (
	reUsername   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_-]{0,30}$`)
	reQuotaSpec  = regexp.MustCompile(`^[1-9][0-9]*[KMGTkmgt]?$`)
	reCPUQuota   = regexp.MustCompile(`^[0-9]+(\.[0-9]+)?%$`)
	reMemorySpec = regexp.MustCompile(`^([1-9][0-9]*[KMGTP]?|[0-9]+(\.[0-9]+)?%|infinity)$`)
	reGPUIDs     = regexp.MustCompile(`^[0-9]+(,[0-9]+)*$`)
)

// ValidateBackupFormat ensures format is one of the supported archive strategies.
func ValidateBackupFormat(format string) error {
	switch strings.TrimSpace(format) {
	case "zstd", "squashfs", "cram", "xz", "rsync":
		return nil
	default:
		return fmt.Errorf("不支持的备份格式 %q（可选: zstd / squashfs / cram / xz / rsync）", format)
	}
}

// ValidateGPUIDs enforces empty or comma-separated non-negative GPU indices (e.g. "0" or "0,1").
func ValidateGPUIDs(ids string) error {
	s := strings.TrimSpace(ids)
	if s == "" {
		return nil
	}
	if !reGPUIDs.MatchString(s) {
		return fmt.Errorf("无效的 GPU 卡号列表 %q（示例: 0 或 0,1）", ids)
	}
	return nil
}

// ValidateUsername enforces strict Linux username syntax and blocks option injection.
func ValidateUsername(u string) error {
	if !reUsername.MatchString(u) || strings.EqualFold(u, "root") {
		return fmt.Errorf("非法用户名 %q（需以字母或下划线开头，仅含字母/数字/_/-，最长31字符）", u)
	}
	return nil
}

func ValidatePassword(p string) error {
	if p == "" || strings.ContainsAny(p, "\r\n\x00") {
		return errors.New("密码不能为空或含换行/NUL字符")
	}
	return nil
}

func GeneratePassword() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return "Aa!" + hex.EncodeToString(b[:]), nil
}

// ValidateIP enforces strict IPv4/IPv6 parsing.
func ValidateIP(ip string) error {
	if net.ParseIP(strings.TrimSpace(ip)) == nil {
		return fmt.Errorf("无效的 IP 地址: %q", ip)
	}
	return nil
}

// ValidateQuota enforces positive quota values such as 500G, 1T, 100M.
func ValidateQuota(q string) error {
	if !reQuotaSpec.MatchString(q) {
		return fmt.Errorf("无效的配额格式 %q（示例: 500G, 1T, 100M）", q)
	}
	return nil
}

// ValidateCPUQuota enforces systemd CPUQuota= syntax (positive percentage, e.g. 50%, 150%).
func ValidateCPUQuota(c string) error {
	if !reCPUQuota.MatchString(c) {
		return fmt.Errorf("无效的 CPU 配额 %q（示例: 50%%, 150%%）", c)
	}
	numStr := strings.TrimSuffix(c, "%")
	v, err := strconv.ParseFloat(numStr, 64)
	if err != nil || v <= 0 {
		return fmt.Errorf("CPU 配额必须大于 0%%: %q", c)
	}
	return nil
}

// ValidateMemoryLimit enforces systemd MemoryMax= syntax (e.g. 8G, 512M, 50%, infinity).
func ValidateMemoryLimit(mem string) error {
	if !reMemorySpec.MatchString(mem) {
		return fmt.Errorf("无效的内存限制 %q（示例: 8G, 512M, 50%%, infinity）", mem)
	}
	return nil
}

// ValidateHomeDir ensures an absolute path without traversal or control characters.
func ValidateHomeDir(p string) error {
	if !strings.HasPrefix(p, "/") || p == "/" || strings.HasSuffix(p, "/") {
		return fmt.Errorf("主目录必须为完整绝对路径且不能以 / 结尾（示例: /home/alice）: %q", p)
	}
	if strings.Contains(p, "..") || strings.ContainsAny(p, " \t\r\n") {
		return fmt.Errorf("主目录包含非法字符或相对路径段: %q", p)
	}
	for _, r := range p {
		if r < 32 || r == 127 {
			return fmt.Errorf("主目录包含控制字符")
		}
	}
	return nil
}

// ValidateReason prevents newline/control character injection in reason strings.
func ValidateReason(r string) error {
	if len([]rune(r)) > 128 {
		return errors.New("原因描述过长（最多 128 字符）")
	}
	for _, ch := range r {
		if ch < 32 || ch == 127 {
			return errors.New("原因描述不能包含换行或控制字符")
		}
	}
	return nil
}

// Executor abstracts shell script invocation so the TUI can be thoroughly unit-tested offline.
type Executor interface {
	Run(args ...string) (stdout string, stderr string, err error)
	RunWithStdin(stdin string, args ...string) (stdout string, stderr string, err error)
}

type OSExecutor struct {
	ProjectRoot string
	Timeout     time.Duration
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
	timeout := e.Timeout
	if timeout <= 0 {
		timeout = defaultCommandTimeout
	}
	// Backups & verification may take longer than regular read commands.
	if len(args) > 0 && strings.HasSuffix(args[0], "rl-backup-run.sh") {
		for _, a := range args[1:] {
			if a == "--verify" || a == "--format" {
				timeout = longCommandTimeout
				break
			}
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	cmd := exec.CommandContext(ctx, "bash", args...)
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
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return outBuf.String(), errBuf.String(), fmt.Errorf("命令执行超时 (%s)", timeout)
	}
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

type ProcMetrics struct {
	Load        string
	MemUsedGiB  float64
	MemTotalGiB float64
	MemPct      float64
	Uptime      string
	Summary     string
}

type Backend struct {
	Root string
	Exec Executor
}

func NewBackend(root string) *Backend {
	return &Backend{
		Root: root,
		Exec: OSExecutor{ProjectRoot: root, Timeout: defaultCommandTimeout},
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
	if ValidateUsername(username) != nil {
		return ""
	}
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-user-manage.sh"), "info", username)
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadUserQuota(username string) string {
	if ValidateUsername(username) != nil {
		return ""
	}
	// 优先调用双维度配额接口（配额计费 UID 归属 vs 目录实际占用含异属主文件）
	dualOut, _, dualErr := b.Exec.Run(b.ScriptPath("scripts/rl-user-quota.sh"), "--dual", username)
	if dualErr == nil {
		parts := strings.Split(strings.TrimSpace(dualOut), ":")
		if len(parts) >= 4 {
			qUsed, e1 := strconv.ParseInt(parts[0], 10, 64)
			qLimit, e2 := strconv.ParseInt(parts[1], 10, 64)
			actBytes, e3 := strconv.ParseInt(parts[2], 10, 64)
			forBytes, e4 := strconv.ParseInt(parts[3], 10, 64)
			if e1 == nil && e2 == nil && e3 == nil && e4 == nil {
				var lines []string
				if qLimit > 0 {
					pct := float64(qUsed) * 100 / float64(qLimit)
					lines = append(lines, fmt.Sprintf("配额计费(UID): %s / %s  %s", formatBytes(qUsed), formatBytes(qLimit), renderProgressBar(pct, 12)))
				} else {
					lines = append(lines, fmt.Sprintf("配额计费(UID): %s / 未设上限", formatBytes(qUsed)))
				}
				lines = append(lines, fmt.Sprintf("目录实际占用:  %s", formatBytes(actBytes)))
				if forBytes > 0 {
					lines = append(lines, warnStyle.Render(fmt.Sprintf("⚠ 异属主文件占用: %s (不计入该账号 UID 配额)", formatBytes(forBytes))))
				}
				return strings.Join(lines, "\n  ")
			}
		}
	}

	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-quota.sh"), "--get", username)
	if err != nil {
		return "不可读 (" + firstLine(combineOut(stdout, stderr)) + ")"
	}
	parts := strings.Split(strings.TrimSpace(stdout), ":")
	if len(parts) == 2 {
		used, err1 := strconv.ParseInt(parts[0], 10, 64)
		limit, err2 := strconv.ParseInt(parts[1], 10, 64)
		if err1 == nil && err2 == nil {
			if limit == 0 {
				return fmt.Sprintf("已用 %s / 未设上限", formatBytes(used))
			}
			pct := float64(used) * 100 / float64(limit)
			return fmt.Sprintf("已用 %s / 限额 %s  %s", formatBytes(used), formatBytes(limit), renderProgressBar(pct, 12))
		}
	}
	return strings.TrimSpace(stdout)
}

func (b *Backend) LoadUserResource(username string) string {
	if ValidateUsername(username) != nil {
		return ""
	}
	sCfg, _, _ := b.Exec.Run(b.ScriptPath("scripts/rl-user-resource.sh"), "--get", username)
	sEff, _, effErr := b.Exec.Run(b.ScriptPath("scripts/rl-user-resource.sh"), "--effective", username)
	var lines []string
	cfgTrim := strings.TrimSpace(sCfg)
	if cfgTrim != "" && cfgTrim != ":" {
		parts := strings.SplitN(cfgTrim, ":", 2)
		cpu := nonEmpty(parts[0], "未限制")
		mem := "未限制"
		if len(parts) > 1 {
			mem = nonEmpty(parts[1], "未限制")
		}
		lines = append(lines, fmt.Sprintf("Drop-in 配置: CPU=%s  内存=%s", cpu, mem))
	} else {
		lines = append(lines, "Drop-in 配置: 默认（未限制）")
	}
	if effErr == nil && strings.TrimSpace(sEff) != "" {
		var effParts []string
		for _, ln := range strings.Split(strings.TrimSpace(sEff), "\n") {
			if strings.HasPrefix(ln, "TasksMax=") || strings.HasPrefix(ln, "EffectiveTasksMax=") || strings.HasPrefix(ln, "TasksCurrent=") {
				effParts = append(effParts, ln)
			}
		}
		if len(effParts) > 0 {
			lines = append(lines, "systemd slice: "+strings.Join(effParts, "  "))
		}
	}
	return strings.Join(lines, "\n")
}

func (b *Backend) LoadQuotaHealth() string {
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-user-quota.sh"), "--health")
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
	if err := ValidateUsername(username); err != nil {
		return err.Error()
	}
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--status", username)
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadBackupSchedules() string {
	stdout, stderr, _ := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--schedules")
	return combineOut(stdout, stderr)
}

func (b *Backend) LoadSSHSnapshot() SSHSnapshot {
	var (
		statusOut, statusErr string
		sumOut, sumErr       string
		failOut, failErr     string
		wg                   sync.WaitGroup
	)
	wg.Add(3)
	go func() {
		defer wg.Done()
		statusOut, statusErr, _ = b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "status")
	}()
	go func() {
		defer wg.Done()
		sumOut, sumErr, _ = b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "summary")
	}()
	go func() {
		defer wg.Done()
		failOut, failErr, _ = b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "failures", "15")
	}()
	wg.Wait()

	sumText := combineOut(sumOut, sumErr)
	sumText = strings.ReplaceAll(sumText, "source=sshd -T available, showing parsed file result", "配置来源: sshd_config 文件解析 (sshd -T 可用)")
	sumText = strings.ReplaceAll(sumText, "source=file-parse", "配置来源: sshd_config 文件解析")
	sumText = strings.ReplaceAll(sumText, "<unset>", "未显式配置 (沿用系统默认)")
	snap := SSHSnapshot{
		SummaryText: sumText,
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

func (b *Backend) LoadStorageVisual() string {
	stdout, _, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-quota.sh"), "--storage-tsv")
	if err != nil || strings.TrimSpace(stdout) == "" {
		return mutedStyle.Render("(暂无存储挂载数据)")
	}
	var lines []string
	lines = append(lines, sectionTitleStyle.Render("磁盘存储空间与配额状态"))
	lines = append(lines, mutedStyle.Render(fmt.Sprintf("%s %s %s %s %s  %s",
		padRightWidth("盘符", 8),
		padRightWidth("挂载点", 14),
		padRightWidth("使用率", 18),
		padLeftWidth("已用", 10),
		padLeftWidth("可用", 10),
		"配额状态",
	)))
	for _, raw := range strings.Split(strings.TrimSpace(stdout), "\n") {
		cols := strings.Split(raw, "\t")
		if len(cols) < 8 {
			continue
		}
		label, mp, state, qstate := cols[0], cols[1], cols[2], cols[7]
		if state != "mounted" {
			lines = append(lines, fmt.Sprintf("%s %s %s %s %s  %s",
				padRightWidth(label, 8),
				padRightWidth(mp, 14),
				mutedStyle.Render(padRightWidth("未挂载", 18)),
				padLeftWidth("-", 10),
				padLeftWidth("-", 10),
				mutedStyle.Render("—")))
			continue
		}
		used, _ := strconv.ParseInt(cols[4], 10, 64)
		avail, _ := strconv.ParseInt(cols[5], 10, 64)
		pct, _ := strconv.ParseFloat(cols[6], 64)
		qBadge := renderStatusPill(qstate)
		lines = append(lines, fmt.Sprintf("%s %s %s %s %s  %s",
			padRightWidth(label, 8),
			padRightWidth(mp, 14),
			renderProgressBar(pct, 12),
			padLeftWidth(formatBytes(used), 10),
			padLeftWidth(formatBytes(avail), 10),
			qBadge))
	}
	return strings.Join(lines, "\n")
}

func (b *Backend) LoadSMBStatus() string {
	var (
		storageBlock   string
		s1, e1, s2, e2 string
		s3, e3         string
		err3           error
		wg             sync.WaitGroup
	)
	wg.Add(4)
	go func() {
		defer wg.Done()
		storageBlock = b.LoadStorageVisual()
	}()
	go func() {
		defer wg.Done()
		s1, e1, _ = b.Exec.Run(b.ScriptPath("scripts/rl-smb-manage.sh"), "status")
	}()
	go func() {
		defer wg.Done()
		s2, e2, _ = b.Exec.Run(b.ScriptPath("scripts/rl-smb-manage.sh"), "shares")
	}()
	go func() {
		defer wg.Done()
		s3, e3, err3 = b.Exec.Run(b.ScriptPath("scripts/rl-smb-manage.sh"), "list")
	}()
	wg.Wait()
	smbUsersOut := combineOut(s3, e3)
	if err3 != nil && os.Geteuid() != 0 && (strings.Contains(smbUsersOut, "pdbedit") || strings.TrimSpace(smbUsersOut) == "") {
		smbUsersOut = infoStyle.Render("ℹ 当前为非 root 权限，需 sudo/root 权限读取 SMB 账号列表")
	}
	return fmt.Sprintf("%s\n\n%s\n%s\n\n%s\n%s\n\n%s\n%s",
		storageBlock,
		sectionTitleStyle.Render("[SMB 服务]"), combineOut(s1, e1),
		sectionTitleStyle.Render("[共享目录]"), combineOut(s2, e2),
		sectionTitleStyle.Render("[SMB 账号]"), smbUsersOut)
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
		return b.LoadQuotaHealth()
	case 3:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-doctor.sh"))
		return combineOut(s, e)
	case 5:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "jails")
		return combineOut(s, e)
	default:
		return b.LoadHighRisk("all")
	}
}

func (b *Backend) AuditCancellation(action, target string) error {
	_, _, err := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "audit-cancel", action, target)
	return err
}

var riskResultFilters = []string{"all", "FAILED", "DENIED", "CANCELLED", "PARTIAL", "SUCCESS", "STARTED"}

func riskFilterName(i int) string {
	if i < 0 || i >= len(riskResultFilters) {
		return "all"
	}
	return riskResultFilters[i]
}
func (b *Backend) LoadHighRisk(result string) string {
	out, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "high-risk-audit", "60", "all", result)
	if err != nil {
		return "高危审计不可读：当前账户权限、日志路径或 Python 3 不可用。\n" + combineOut(out, stderr)
	}
	return "筛选： " + result + " · V 切换结果 · x 显示全部\n" + combineOut(out, stderr)
}

func (b *Backend) LoadActions() string {
	s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-action-list.sh"))
	return combineOut(s, e)
}

func (b *Backend) RunBackup(username, format string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	if err := ValidateBackupFormat(format); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-backup-run.sh"), "--format", format, username)
	return combineOut(stdout, stderr), err
}

func (b *Backend) VerifyBackups(username string) (string, error) {
	args := []string{b.ScriptPath("scripts/rl-backup-run.sh"), "--verify"}
	if strings.TrimSpace(username) != "" {
		if err := ValidateUsername(username); err != nil {
			return err.Error(), err
		}
		args = append(args, username)
	}
	stdout, stderr, err := b.Exec.Run(args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHRecordFailure(ip string) (string, error) {
	if err := ValidateIP(ip); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "record-failure", ip)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHCheckIP(ip string) (string, error) {
	if err := ValidateIP(ip); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "check", ip)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHUnbanIP(ip string) (string, error) {
	if err := ValidateIP(ip); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "unban", ip)
	return combineOut(stdout, stderr), err
}

func (b *Backend) SSHConfigurePolicy() (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ssh-guard.sh"), "configure-policy")
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserDisable(username, reason string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	if err := ValidateReason(reason); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-manage.sh"), "disable", username, "--reason", reason)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserEnable(username string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-manage.sh"), "enable", username)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserSetPassword(username, newPass string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	if err := ValidatePassword(newPass); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.RunWithStdin(newPass+"\n", b.ScriptPath("scripts/rl-user-manage.sh"), "passwd", username)
	return combineOut(stdout, stderr), err
}

// UserCreate passes password via stdin (--password-stdin) so it never appears in process argv / ps aux.
func (b *Backend) UserCreate(username, password, homeDir string, miniforge bool) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	if err := ValidatePassword(password); err != nil {
		return err.Error(), err
	}
	if err := ValidateHomeDir(homeDir); err != nil {
		return err.Error(), err
	}
	args := []string{b.ScriptPath("scripts/rl-user-create.sh"), username, "--password-stdin", homeDir}
	if miniforge {
		args = append(args, "--miniforge")
	}
	stdout, stderr, err := b.Exec.RunWithStdin(password+"\n", args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserDelete(username string, backupFirst bool) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	args := []string{b.ScriptPath("scripts/rl-user-manage.sh"), "delete", username, "--yes"}
	if backupFirst {
		args = append(args, "--backup")
	}
	stdout, stderr, err := b.Exec.Run(args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserSetQuota(username, quota string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	if err := ValidateQuota(quota); err != nil {
		return err.Error(), err
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-user-quota.sh"), "--set", username, quota)
	return combineOut(stdout, stderr), err
}

func (b *Backend) UserSetResource(username, cpu, mem string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	if err := ValidateCPUQuota(cpu); err != nil {
		return err.Error(), err
	}
	if err := ValidateMemoryLimit(mem); err != nil {
		return err.Error(), err
	}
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

func firstLine(s string) string {
	s = strings.TrimSpace(s)
	if idx := strings.IndexByte(s, '\n'); idx >= 0 {
		return strings.TrimSpace(s[:idx])
	}
	return s
}

func (b *Backend) LoadReport(tab int) string {
	if tab == 5 {
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-user-resource.sh"), "--ulimit-current")
		return combineOut(s, e)
	}
	sub := "report-summary"
	switch tab {
	case 1:
		sub = "report-quota"
	case 2:
		sub = "report-resource"
	case 3:
		sub = "report-audit"
	case 4:
		sub = "report-jobs"
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), sub)
	out := combineOut(stdout, stderr)
	if strings.TrimSpace(out) == "" && err != nil {
		return "报告生成失败: " + err.Error()
	}
	return out
}

func (b *Backend) ExportReportMarkdown() (string, error) {
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "report-export")
	return combineOut(stdout, stderr), err
}

func (b *Backend) LoadGPUStatus() string {
	s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "gpu-status")
	return combineOut(s, e)
}

func (b *Backend) ApplyGPUPreset(username, preset, gpuIDs string) (string, error) {
	if err := ValidateUsername(username); err != nil {
		return err.Error(), err
	}
	preset = strings.TrimSpace(preset)
	switch preset {
	case "shared", "single-gpu", "multi-gpu", "cpu-only":
	default:
		err := errors.New("预设策略必须是 shared / single-gpu / multi-gpu / cpu-only")
		return err.Error(), err
	}
	if err := ValidateGPUIDs(gpuIDs); err != nil {
		return err.Error(), err
	}
	args := []string{b.ScriptPath("scripts/rl-ops-center.sh"), "gpu-apply", username, preset}
	if strings.TrimSpace(gpuIDs) != "" {
		args = append(args, strings.TrimSpace(gpuIDs))
	}
	stdout, stderr, err := b.Exec.Run(args...)
	return combineOut(stdout, stderr), err
}

func (b *Backend) LoadOpsTab(tab int) string {
	switch tab {
	case 0:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "timers-list")
		return combineOut(s, e)
	case 1:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "network-summary")
		return combineOut(s, e)
	case 2:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "hosts-summary")
		return combineOut(s, e)
	case 3:
		s, e, _ := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "backup-policy")
		return combineOut(s, e)
	default:
		return b.LoadActions()
	}
}

func (b *Backend) RunBackupCleanup(keep string) (string, error) {
	keep = strings.TrimSpace(keep)
	if keep == "" {
		keep = "5"
	}
	n, err := strconv.Atoi(keep)
	if err != nil || n < 1 || n > 365 {
		verr := fmt.Errorf("保留份数必须是 1-365 的整数: %q", keep)
		return verr.Error(), verr
	}
	stdout, stderr, err := b.Exec.Run(b.ScriptPath("scripts/rl-ops-center.sh"), "backup-cleanup", "", keep)
	return combineOut(stdout, stderr), err
}

func formatBytes(b int64) string {
	const (
		kb = 1024.0
		mb = kb * 1024
		gb = mb * 1024
		tb = gb * 1024
	)
	fb := float64(b)
	switch {
	case fb >= tb:
		return fmt.Sprintf("%.2f TiB", fb/tb)
	case fb >= gb:
		return fmt.Sprintf("%.2f GiB", fb/gb)
	case fb >= mb:
		return fmt.Sprintf("%.1f MiB", fb/mb)
	case fb >= kb:
		return fmt.Sprintf("%.1f KiB", fb/kb)
	default:
		return fmt.Sprintf("%d B", b)
	}
}

func readProcMetrics() ProcMetrics {
	var m ProcMetrics
	var parts []string
	if loadRaw, err := os.ReadFile("/proc/loadavg"); err == nil {
		fields := strings.Fields(string(loadRaw))
		if len(fields) >= 3 {
			m.Load = fmt.Sprintf("%s %s %s", fields[0], fields[1], fields[2])
			parts = append(parts, "负载 Load: "+m.Load)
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
			m.MemUsedGiB = float64(usedKB) / 1048576.0
			m.MemTotalGiB = float64(totalKB) / 1048576.0
			m.MemPct = float64(usedKB) * 100 / float64(totalKB)
			parts = append(parts, fmt.Sprintf("内存 Mem: %.1f / %.1f GiB (%.0f%%)", m.MemUsedGiB, m.MemTotalGiB, m.MemPct))
		}
	}
	if uptimeRaw, err := os.ReadFile("/proc/uptime"); err == nil {
		var secs float64
		_, _ = fmt.Sscanf(string(uptimeRaw), "%f", &secs)
		dur := time.Duration(secs) * time.Second
		days := int(dur.Hours()) / 24
		hrs := int(dur.Hours()) % 24
		mins := int(dur.Minutes()) % 60
		m.Uptime = fmt.Sprintf("%dd %dh %dm", days, hrs, mins)
		parts = append(parts, "运行时长 Uptime: "+m.Uptime)
	}
	m.Summary = strings.Join(parts, "   |   ")
	return m
}

// ClassicMenuTeaCmd isolates exec.Command for the legacy menu inside the backend layer
// so the MVU frontend (model.go / update.go / views.go) never imports os/exec.
func (b *Backend) ClassicMenuTeaCmd(onDone func(error) tea.Msg) tea.Cmd {
	cmd := exec.Command("bash", b.ScriptPath("user_manager.sh"))
	cmd.Dir = b.Root
	return tea.ExecProcess(cmd, onDone)
}

// Hostname returns the local host name via the backend layer.
func (b *Backend) Hostname() string {
	host, err := os.Hostname()
	if err != nil || host == "" {
		return "localhost"
	}
	return host
}
