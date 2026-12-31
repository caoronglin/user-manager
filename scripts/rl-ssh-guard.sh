#!/bin/bash
# rl-ssh-guard.sh - SSH 登录前提示、失败计数、3次封禁5分钟与状态查询工具
set -Eeuo pipefail
IFS=$'\n\t'

trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-ssh-guard.sh <子命令|选项>

子命令:
  status                    查看 SSH 防爆破状态与被封禁 IP 列表
  summary                   查看 sshd 安全基线配置摘要
  jails [名称]              查看实际 Fail2ban jail 与被封 IP（无权限时明确提示）
  failures [行数]           查看最近 SSH 认证失败日志 (默认 20)
  check <IP>                检查指定 IP 是否处于 5 分钟封禁期
  record-failure <IP>       记录一次 SSH 密码失败（第3次起返回"已失败3次，该IP将被封禁5分钟"）
  record-success <IP>       登录成功后清空该 IP 失败计数
  unban <IP>                解除指定 IP 封禁
  configure-banner          写入 SSH 登录前警告 Banner 与 MaxAuthTries=3 drop-in
  configure-policy          一键配置 SSH 登录前提示 + Fail2ban(3次/5分钟) + PAM 联动
  --pam                     供 PAM pam_exec.so 调用（自动读取 PAM_RHOST 与 PAM_TYPE）
  -h, --help                显示此帮助
EOF
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" || $# -eq 0 ]] && {
    rl_usage
    exit 0
}

cd "$rl_project_root" || exit 1
SCRIPT_DIR="$rl_project_root"
LIB_DIR="$rl_project_root/lib"
source "$rl_project_root/lib/bootstrap.sh"
um_load_profile minimal
source "$LIB_DIR/security_baseline_core.sh"

subcmd="$1"
shift

case "$subcmd" in
status)
    security_baseline_ssh_guard_status "${1:-}" || exit $?
    ;;
jails)
    (($# <= 1)) || exit 2
    security_baseline_fail2ban_readonly "${1:-all}" || exit $?
    ;;
summary)
    security_baseline_sshd_summary || exit $?
    ;;
failures)
    security_baseline_show_recent_auth_failures "${1:-20}" || exit $?
    ;;
check)
    [[ $# -ge 1 ]] || {
        echo "用法: rl-ssh-guard.sh check <IP>" >&2
        exit 2
    }
    security_baseline_ssh_guard_check_ip "$1" "${2:-}" || exit $?
    ;;
record-failure | fail)
    [[ $# -ge 1 ]] || {
        echo "用法: rl-ssh-guard.sh record-failure <IP>" >&2
        exit 2
    }
    security_baseline_ssh_guard_record_failure "$1" "${2:-}" || exit $?
    ;;
record-success | success)
    [[ $# -ge 1 ]] || {
        echo "用法: rl-ssh-guard.sh record-success <IP>" >&2
        exit 2
    }
    security_baseline_ssh_guard_record_success "$1" || exit $?
    ;;
unban)
    [[ $# -ge 1 ]] || {
        echo "用法: rl-ssh-guard.sh unban <IP>" >&2
        exit 2
    }
    security_baseline_ssh_guard_unban "$1" || exit $?
    ;;
configure-banner)
    security_baseline_configure_ssh_banner "${1:-}" || exit $?
    ;;
configure-policy)
    security_baseline_configure_ssh_3strike_policy || exit $?
    ;;
--pam)
    # PAM auth stage hook: PAM_RHOST carries remote IP; stdout is shown to client when configured with stdout
    pam_ip="${PAM_RHOST:-${1:-}}"
    [[ -z "$pam_ip" || "$pam_ip" == "localhost" ]] && exit 0
    if [[ "${PAM_TYPE:-auth}" == "open_session" ]]; then
        security_baseline_ssh_guard_record_success "$pam_ip" >/dev/null 2>&1 || true
        exit 0
    fi
    if ! err_msg=$(security_baseline_ssh_guard_check_ip "$pam_ip" 2>&1 >/dev/null); then
        printf '%s\n' "$err_msg"
        exit 1
    fi
    exit 0
    ;;
*)
    echo "未知子命令: $subcmd" >&2
    rl_usage >&2
    exit 2
    ;;
esac
