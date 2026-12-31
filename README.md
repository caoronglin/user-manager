# User Manager

Ubuntu/Debian 多用户服务器运维管理工具。项目采用 **Go Bubble Tea 全屏 TUI** 作为默认交互界面，复用成熟的 **Bash 业务内核**，并提供统一的 `scripts/rl.sh` / `scripts/rl-*.sh` 命令行入口与跨主机只读探测能力（**已全面取消 Web 控制台与只读快照/spool 链路**）。

## Quick Start

- **默认入口**：`bash run.sh`（交互式终端下默认启动 Bubble Tea 全屏 TUI）
- **显式启动 TUI**：`bash run.sh --tui`
- **经典交互菜单**：`bash run.sh --cli` 或 `bash run.sh --no-tui`（直达 `user_manager.sh`）
- **Bash 回退 TUI**：`bash tui_manager.sh --bash`
- **统一运维 CLI**：`bash run.sh <子命令>` 或 `bash scripts/rl.sh <域> ...`
  - 运维自检：`bash run.sh doctor [--json]`
  - 用户生命周期：`bash run.sh user <list|create|info|disable|enable|passwd|delete|quota|resource> ...`
  - 高压缩备份：`bash run.sh backup <run|status|list|verify|schedules|all> [--format zstd|squashfs|cram|xz|rsync]`
  - SSH 防爆破守卫：`bash run.sh ssh <status|summary|failures|check|record-failure|unban|configure-policy> ...`
  - 报告 / GPU / 运维中心：`bash run.sh report <summary|quota|resource|jobs|audit|export>`、`bash run.sh gpu <status|presets|get|apply>`、`bash run.sh ops <subcmd>`

```bash
bash run.sh
```

## 核心特性与近期优化

### 1. Bubble Tea 全屏 TUI (`tui/`)
- 基于 `github.com/charmbracelet/bubbletea`、`bubbles` 与 `lipgloss` 构建，支持键盘快捷键与鼠标点击/滚轮交互。
- 整合 9 大运维视图：`1 概览仪表盘`、`2 用户管理`（搜索/详情/配额/资源/密码/启停/安全删除）、`3 备份与压缩`、`4 SSH 防爆破`、`5 存储与 SMB`、`6 监控与 GPU`（含 GPU 预设调度）、`7 审计与高危`、`8 运维与定时`、`9 报告与作业`（纯文本/Markdown 导出），并支持无缝切换至经典 CLI (`c`)。
- 采用 `sync.WaitGroup` 并发采集只读指标、标签页过期消息丢弃机制、CJK 终端宽字符边界裁剪（`EastAsianWidth = false`）与严格输入校验（用户名/IP/配额/CPU/内存/备份格式/GPU 卡号）。
- `tui_manager.sh` 自动探测或缓存编译 `um-tui`，并在无 Go 工具链时平滑回退到修复后的 Bash TUI（已补齐 `backup_excludes.sh` / `backup_verify.sh` 模块加载）。

### 2. 高压缩备份与强校验契约 (`lib/backup_core.sh`, `lib/backup_verify.sh`)
- 支持 `zstd` (`.tar.zst` 默认)、`squashfs` (`.sqfs`)、`cram` (`.cramfs`，缺少 `mkfs.cramfs` 时自动降级至 `squashfs`/`zstd`)、`xz` (`.tar.xz`) 与传统 `rsync` 目录增量策略。
- 修复定时备份、串行/并行批量备份缺少 `.sha256` 校验、并行脚本缺少 `BACKUP_ROOT`、批次恢复跳过 `verify_before_restore` 与恢复前保护检查等问题，并在定时备份任务中加入 `flock` 防重入锁。

### 3. SSH 登录前安全警告与 3 次失败封禁 5 分钟 (`lib/security_baseline_core.sh`, `scripts/rl-ssh-guard.sh`)
- 配置 OpenSSH 登录前 `Banner` (`/etc/ssh/user-manager-banner`) 与 `/etc/ssh/sshd_config.d/90-user-manager-banner.conf` (`MaxAuthTries 3`)。
- Fail2ban `sshd.local` 默认策略收敛为 **3 次失败 / 300s 窗口 / 封禁 300s（5 分钟）**。
- `rl-ssh-guard.sh` 提供 `flock` 并发安全的单 IP 失败计数与 PAM `pam_exec` 联动；同一 IP 连续 3 次密码失败及封禁期间返回精确报错：
  `已失败3次，该IP将被封禁5分钟`

## Standalone Scripts & Unified CLI

| 脚本 | 用途 |
|---|---|
| `scripts/rl.sh` | 统一运维命令行分发器（`doctor` / `user` / `backup` / `ssh` / `smb` / `quota` / `resource` / `audit` / `hosts` / `report` / `gpu` / `ops` / `actions`） |
| `scripts/rl-ops-center.sh` | 扩展运维中心（原生 Markdown 运维报告、GPU 状态与预设调度、systemd 定时任务、备份保留策略、网络防火墙与高危审计） |
| `scripts/rl-doctor.sh` | 压缩工具链、TUI 二进制、SSH Banner/封禁策略与运行目录健康体检（支持 `--json`） |
| `scripts/rl-ssh-guard.sh` | SSH 登录前提示、IP 3 次失败封禁 5 分钟状态机、PAM/Fail2ban 联动与解封工具 |
| `scripts/rl-user-manage.sh` | 用户详情 (`info`)、停用/恢复 (`disable`/`enable`)、改密 (`passwd`) 与安全删除 (`delete --yes --backup`) |
| `scripts/rl-user-list.sh` | 列出所有托管用户（支持 `--plain` / `--json`） |
| `scripts/rl-user-create.sh` | 创建或更新托管用户（可选 `--miniforge`） |
| `scripts/rl-user-quota.sh` | 查询/设置用户磁盘配额及配额健康检查 |
| `scripts/rl-user-resource.sh` | 查询/设置/重置用户 systemd 资源限制 |
| `scripts/rl-backup-run.sh` | 执行高压缩备份、查看状态/列表/计划及校验 `.sha256` 完整性 |
| `scripts/rl-smb-manage.sh` | Samba 服务、用户账号、共享段与 `include` 托管状态管理 |
| `scripts/rl-audit-query.sh` | 查询操作与安全审计日志 |
| `scripts/rl-system-overview.sh` | 系统概览及主要资源快照 |
| `scripts/rl-hosts.sh` / `scripts/rl-remote-entry.sh` | 跨主机只读 Inventory、`host.probe` / `gpu.summary` 执行计划与远端只读入口 |
| `scripts/rl-action-list.sh` | 列出 `action_registry` 全部已注册运维动作 |
| `scripts/rl-mail-test.sh` | 发送邮件测试验证（不触发批量报告） |
| `scripts/check_sensitive_files.sh` | 检查敏感文件与密钥泄露 |

## Testing

运行 Go Bubble Tea TUI 测试与静态检查：

```bash
cd tui && go vet ./... && CGO_ENABLED=1 go test -race -v ./...
```

运行完整分级回归：

```bash
bash tests/run_regression.sh --level all
```

仅运行核心行为回归：

```bash
bash tests/run_regression.sh --level p1
```

默认 P1 不重复跑全量 ShellCheck（CI 已有独立 ShellCheck job）；如需本地执行 ShellCheck warning 门禁：

```bash
bash tests/run_regression.sh --level p1 --include-lint
```

运行敏感文件与密钥扫描：

```bash
bash scripts/check_sensitive_files.sh .
```

> **可执行位注意事项**：`tests/test_scripts.sh`、`tests/test_remote_cli.sh`、`tests/test_rl_privilege.sh` 会直接以可执行方式调用 `scripts/rl-*.sh`。若这些脚本丢失可执行位或工作区挂载在不支持 POSIX 执行位的 CIFS/SMB 上，请在 ext4 目录或确保执行 `chmod +x scripts/*.sh tests/*.sh run.sh tui_manager.sh user_manager.sh` 后运行回归。

## Documentation

- 版本变更记录：[`CHANGELOG.md`](CHANGELOG.md)
- 项目当前状态与实测验证记录：[`docs/STATUS.md`](docs/STATUS.md)
- 阶段与功能完成度清单：[`docs/PROGRESS.md`](docs/PROGRESS.md)
- 架构设计与功能说明：[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
- 模块分层、目录结构与回归说明：[`docs/DEEPWIKI.md`](docs/DEEPWIKI.md)
- SSH 主机与 GPU 只读探测：[`docs/REMOTE_HOSTS.md`](docs/REMOTE_HOSTS.md)
- Ubuntu 26.04 ext4/tmpfs 配额与 PAM limits 说明：[`docs/UBUNTU26_QUOTA_RESOURCE.md`](docs/UBUNTU26_QUOTA_RESOURCE.md)
- PR 模板与提交流程：[`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md)


### HPC 普通用户操作

- `bash run.sh ssh jails` 查看 Fail2ban 的实际 jail 和封禁 IP；无 socket 访问许可时明确报告不可见，不尝试 sudo。
- `bash run.sh resource --ulimit-current` 查看当前会话资源限制；`bash run.sh resource --ulimit-plan nofile 4096 4096` 生成本会话或作业内的安全配置预览，不会修改 PAM、其他用户或提交作业。
- `bash run.sh ops backup-preview /实际/备份目录 7 3` 预览保留期外的候选快照，列出预计占用，不删除。保留最近至少 3 份，同时保留 7 天内的快照；共享硬链接使实际释放量可能更小。已有定时任务不会自动升级，须管理员检查其脚本、目标路径和策略。
- TUI 新建/改密码：保留原始空格与大小写，Ctrl+G 生成 128-bit 随机密码，Ctrl+E 显示/隐藏。手动密码不做强制长度或字符类别检查，非空且符合系统密码传输约束，仍遵循系统 PAM 本身的策略。
- Conda 的 conda-forge / bioconda 配置使用同一镜像基址并启用严格优先级。用户可通过 `USER_MANAGER_CONDA_MIRROR` 配置经验证的 HTTPS 镜像。西湖大学在 [Bioconductor 官方列表](https://bioconductor.org/about/mirrors/) 有注册地址 `https://mirrors.westlake.edu.cn/bioconductor`（R 可用 `options(BioC_mirror="https://mirrors.westlake.edu.cn/bioconductor")` 选择）；它不是 Bioconda 镜像。尚未证实该站点的 Conda channels 可访问，不强行替换可用的 Conda 站点。

### SSH 终端收尾：导航、输入和恢复

运行 `bash run.sh --tui`。按 **Ctrl+K** 输入中文页面名或 `backup`、`fail2ban` 等关键词，↑↓ 选择，Enter 只打开页面；数字键及 Tab 仍可用。按 **?** 看快捷键，↑↓ 或 PgUp/PgDn 翻页，Esc 返回。宽度不足 46 列或高度不足 19 行时，会暂停交互并保留原页面；放大即可恢复。

密码框默认遮蔽，Ctrl+G 生成，Ctrl+E 临时显示。表单 Enter 先到下一项，只有最后一项才确认。概览或 SSH 页面修改 SSH 策略前必须键入 **APPLY**。这不会赋予额外权限，也不会自动操作其他 HPC 节点。

自动清理预览只统计与实际自动清理相同的快照类型。未指定恢复点时按修改时间从可恢复类型中选择，恢复前副本不属于自动清理范围。实际恢复与清理仍需操作员核对和授权。

Miniforge 安装只接受尚不存在的目录，不覆盖已有环境。请另选新路径安装并验证；失败时保留现场，不自动删除部分文件。


### 高危操作审计（SSH/HPC）
按 TUI **7 审计 / x 高危**，按 **v** 切换结果（失败、拒绝、取消、部分成功等）；CLI：`bash run.sh ops high-risk-audit 80 backup FAILED`（类别/结果可为 `all`）。
日志仅覆盖 User Manager 发起的操作及新版受管清理脚本，并非系统全局审计；普通用户只能查看自己的账户记录。
日志以 JSON Lines 记录实际登录/有效 UID、UTC 时间、主机、类别、类型化目标、确认状态、结果及关联事件 ID，不记录口令、命令原文、自由文本理由或令牌。sudo 上下文仅作提示，非独立可信身份凭据。
普通用户默认路径 ~/.local/state/user-manager/audit/high_risk_audit.log；root 默认 /var/log/user-manager/high-risk/high_risk_audit.log。目录须 0700，文件 0600；配置 HIGH_RISK_AUDIT_DIR 可选专用安全绝对路径。无 Python 3、日志目录不安全、锁或写入失败时，受审计的危险操作不执行；如结果写入失败，需人工核实，不应盲目重试。
自动轮转 5 MiB，最多五个历史文件，写入时清理超过 90 天的历史。普通用户可删除自己的文件，不能替代 root 管理的防篡改独立审计。既有定时脚本须由管理员重新配置并部署到可信 root 所有、无组/其他人写权限的路径后才会采用新版审计清理；不自动改动现有 cron。
