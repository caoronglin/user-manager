#!/bin/bash
# rl-doctor.sh - 系统运维健康自检工具（支持纯文本与 --json 输出）
set -Eeuo pipefail
IFS=$'\n\t'

trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-doctor.sh [选项]

检查项目:
  1. 高压缩备份工具链 (zstd / mksquashfs / unsquashfs / xz / rsync / tar)
  2. Bubble Tea TUI 二进制与 Go 运行时状态
  3. SSH 登录前安全提示 Banner 与 3 次失败封禁 5 分钟守卫策略
  4. 系统工具与配额/服务依赖 (jq / flock / systemctl / fail2ban-client / setquota / repquota)
  5. 运行目录与审计日志路径可写性 (DATA_DIR / LOG_DIR / BACKUP_ROOT)

选项:
  --json      输出结构化 JSON（供脚本或 TUI 解析）
  -h, --help  显示此帮助
EOF
}

json_mode=0
while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
        rl_usage
        exit 0
        ;;
    --json)
        json_mode=1
        shift
        ;;
    *)
        echo "未知参数: $1" >&2
        rl_usage >&2
        exit 2
        ;;
    esac
done

cd "$rl_project_root" || exit 1
SCRIPT_DIR="$rl_project_root"
LIB_DIR="$rl_project_root/lib"
export SUDO_NONINTERACTIVE=1
source "$rl_project_root/lib/bootstrap.sh"
um_load_profile minimal
source "$LIB_DIR/security_baseline_core.sh"

pass_count=0
warn_count=0
fail_count=0
declare -a report_rows=()

add_check() {
    local status="$1" item="$2" detail="$3"
    case "$status" in
    ok) ((pass_count += 1)) ;;
    warn) ((warn_count += 1)) ;;
    fail) ((fail_count += 1)) ;;
    esac
    report_rows+=("${status}"$'\t'"${item}"$'\t'"${detail}")
}

check_bin() {
    local name="$1" req="${2:-opt}"
    if command -v "$name" >/dev/null 2>&1; then
        add_check "ok" "cmd:$name" "$(command -v "$name")"
    elif [[ "$req" == "req" ]]; then
        add_check "fail" "cmd:$name" "missing (required)"
    else
        add_check "warn" "cmd:$name" "missing (optional)"
    fi
}

# 1. 压缩备份工具链
check_bin tar req
check_bin sha256sum req
check_bin zstd opt
check_bin mksquashfs opt
check_bin unsquashfs opt
check_bin xz opt
check_bin rsync opt
if command -v mkfs.cramfs >/dev/null 2>&1; then
    add_check "ok" "cmd:mkfs.cramfs" "$(command -v mkfs.cramfs)"
else
    add_check "warn" "cmd:mkfs.cramfs" "missing (BACKUP_FORMAT=cram will fallback to squashfs/zstd)"
fi

# 2. Bubble Tea TUI 与 Go 工具链
if [[ -x "$rl_project_root/tui/bin/um-tui" ]]; then
    add_check "ok" "tui:binary" "$rl_project_root/tui/bin/um-tui"
elif command -v go >/dev/null 2>&1; then
    add_check "ok" "tui:go-toolchain" "$(go version)"
else
    add_check "warn" "tui:bubbletea" "um-tui binary & go missing (fallback Bash TUI only)"
fi

# 3. SSH 登录前警告 + 3次失败封禁策略
if [[ -f "$SECURITY_BASELINE_SSH_BANNER_FILE" ]]; then
    add_check "ok" "ssh:banner" "$SECURITY_BASELINE_SSH_BANNER_FILE"
else
    add_check "warn" "ssh:banner" "not configured ($SECURITY_BASELINE_SSH_BANNER_FILE)"
fi

if [[ -f "$SECURITY_BASELINE_FAIL2BAN_JAIL_DIR/sshd.local" ]]; then
    add_check "ok" "ssh:fail2ban-jail" "$SECURITY_BASELINE_FAIL2BAN_JAIL_DIR/sshd.local"
else
    add_check "warn" "ssh:fail2ban-jail" "not configured ($SECURITY_BASELINE_FAIL2BAN_JAIL_DIR/sshd.local)"
fi

if [[ -x "$rl_project_root/scripts/rl-ssh-guard.sh" || -f "$rl_project_root/scripts/rl-ssh-guard.sh" ]]; then
    add_check "ok" "ssh:3strike-guard" "threshold=${SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES} ban=${SECURITY_BASELINE_SSH_GUARD_BAN_SECONDS}s"
fi

# 4. 关键系统工具
for tool in jq flock systemctl fail2ban-client setquota repquota pdbedit; do
    check_bin "$tool" opt
done

# 5. 运行目录检查
for dir_label in "DATA_DIR:$DATA_DIR" "LOG_DIR:$LOG_DIR" "BACKUP_ROOT:$BACKUP_ROOT"; do
    label="${dir_label%%:*}"
    path="${dir_label#*:}"
    if [[ -d "$path" ]]; then
        if [[ -w "$path" ]]; then
            add_check "ok" "dir:$label" "$path (writable)"
        else
            add_check "warn" "dir:$label" "$path (exists, read-only for UID $EUID)"
        fi
    else
        add_check "warn" "dir:$label" "$path (not created yet)"
    fi
done

if ((json_mode == 1)); then
    if ! command -v jq >/dev/null 2>&1; then
        echo "错误: --json 需要 jq" >&2
        exit 1
    fi
    printf '%s\n' "${report_rows[@]}" | jq -R -s \
        --argjson pass "$pass_count" \
        --argjson warn "$warn_count" \
        --argjson fail "$fail_count" '
        split("\n")
        | map(select(length > 0))
        | map(split("\t") | {status: .[0], check: .[1], detail: .[2]})
        | {summary: {pass: $pass, warn: $warn, fail: $fail}, checks: .}
    '
else
    printf '=== 系统运维健康检查 (Doctor) ===\n'
    printf '默认备份格式: %s | SSH 封禁阈值: %s次/%ss\n\n' \
        "${BACKUP_FORMAT:-zstd}" \
        "${SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES}" \
        "${SECURITY_BASELINE_SSH_GUARD_BAN_SECONDS}"
    for row in "${report_rows[@]}"; do
        IFS=$'\t' read -r st item detail <<<"$row"
        case "$st" in
        ok) printf '  [OK]   %-24s %s\n' "$item" "$detail" ;;
        warn) printf '  [WARN] %-24s %s\n' "$item" "$detail" ;;
        fail) printf '  [FAIL] %-24s %s\n' "$item" "$detail" ;;
        esac
    done
    printf '\n汇总: %d 通过, %d 警告, %d 失败\n' "$pass_count" "$warn_count" "$fail_count"
fi

((fail_count == 0))
