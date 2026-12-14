#!/bin/bash
# rl.sh - 统一运维命令行入口（整合所有 standalone scripts）
set -Eeuo pipefail
IFS=$'\n\t'

trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl.sh <域> [子命令与参数...]

可用域:
  tui                                      启动 Bubble Tea 全屏 TUI
  cli                                      启动经典交互式 CLI
  doctor [--json]                          运维系统体检
  overview                                 系统概览与硬件状态
  user <list|create|info|disable|enable|passwd|delete|quota|resource> ...
                                           用户全生命周期管理
  backup <run|status|list|verify|schedules|all> ...
                                           高压缩备份与校验恢复
  ssh <status|summary|failures|check|record-failure|record-success|unban|configure-banner|configure-policy> ...
                                           SSH 登录前提示与 3 次失败封禁 5 分钟守卫
  smb ...                                  Samba 共享与账号管理
  quota ...                                磁盘配额管理
  resource ...                             CPU/内存资源配额管理
  audit ...                                审计日志查询
  hosts ...                                集群主机批量探测
  actions ...                              动作注册表查询
  mail ...                                 邮件通知测试
  report <summary|quota|resource|jobs|high-risk|audit|export> ...
                                           TUI/终端原生运维报告（纯文本/Markdown）
  gpu <status|presets|get|apply> ...       GPU 状态与预设调度策略
  ops <subcmd> ...                         定时任务/备份策略/网络防火墙/高危审计
  -h, --help                               显示此帮助
EOF
}

[[ $# -eq 0 || "${1:-}" == "-h" || "${1:-}" == "--help" ]] && {
    rl_usage
    exit 0
}

domain="$1"
shift

case "$domain" in
tui)
    exec bash "$rl_project_root/tui_manager.sh" "$@"
    ;;
cli)
    exec bash "$rl_project_root/user_manager.sh" "$@"
    ;;
doctor)
    exec bash "$rl_script_dir/rl-doctor.sh" "$@"
    ;;
overview)
    exec bash "$rl_script_dir/rl-system-overview.sh" "$@"
    ;;
user | users)
    sub="${1:-list}"
    [[ $# -gt 0 ]] && shift
    case "$sub" in
    list) exec bash "$rl_script_dir/rl-user-list.sh" "$@" ;;
    create) exec bash "$rl_script_dir/rl-user-create.sh" "$@" ;;
    quota) exec bash "$rl_script_dir/rl-user-quota.sh" "$@" ;;
    resource) exec bash "$rl_script_dir/rl-user-resource.sh" "$@" ;;
    info | disable | enable | passwd | delete)
        exec bash "$rl_script_dir/rl-user-manage.sh" "$sub" "$@"
        ;;
    -h | --help)
        bash "$rl_script_dir/rl-user-list.sh" --help
        echo ""
        bash "$rl_script_dir/rl-user-manage.sh" --help
        exit 0
        ;;
    *)
        echo "未知 user 子命令: $sub" >&2
        exit 2
        ;;
    esac
    ;;
backup)
    if [[ $# -eq 0 || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        exec bash "$rl_script_dir/rl-backup-run.sh" --help
    fi
    sub="$1"
    case "$sub" in
    run)
        shift
        exec bash "$rl_script_dir/rl-backup-run.sh" "$@"
        ;;
    status | verify)
        shift
        exec bash "$rl_script_dir/rl-backup-run.sh" "--$sub" "$@"
        ;;
    list | schedules | all)
        shift
        exec bash "$rl_script_dir/rl-backup-run.sh" "--$sub" "$@"
        ;;
    *)
        exec bash "$rl_script_dir/rl-backup-run.sh" "$@"
        ;;
    esac
    ;;
ssh | security)
    exec bash "$rl_script_dir/rl-ssh-guard.sh" "$@"
    ;;
smb)
    exec bash "$rl_script_dir/rl-smb-manage.sh" "$@"
    ;;
quota)
    exec bash "$rl_script_dir/rl-user-quota.sh" "$@"
    ;;
resource)
    exec bash "$rl_script_dir/rl-user-resource.sh" "$@"
    ;;
audit)
    exec bash "$rl_script_dir/rl-audit-query.sh" "$@"
    ;;
hosts)
    exec bash "$rl_script_dir/rl-hosts.sh" "$@"
    ;;
report)
    sub="${1:-summary}"
    [[ $# -gt 0 ]] && shift
    exec bash "$rl_script_dir/rl-ops-center.sh" "report-${sub#--}" "$@"
    ;;
gpu)
    sub="${1:-status}"
    [[ $# -gt 0 ]] && shift
    exec bash "$rl_script_dir/rl-ops-center.sh" "gpu-${sub#--}" "$@"
    ;;
ops)
    exec bash "$rl_script_dir/rl-ops-center.sh" "$@"
    ;;
actions)
    exec bash "$rl_script_dir/rl-action-list.sh" "$@"
    ;;
mail)
    exec bash "$rl_script_dir/rl-mail-test.sh" "$@"
    ;;
*)
    echo "未知运维域: $domain" >&2
    rl_usage >&2
    exit 2
    ;;
esac
