#!/bin/bash
# rl-backup-run.sh - 用户备份与完整性验证统一入口
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-backup-run.sh [选项] [用户名]

默认模式（仅传 <用户名>）:
  对指定用户执行高压缩备份并生成 .sha256 校验清单。

选项:
  --format <fmt>   备份格式: zstd(默认) | squashfs | cram | xz | rsync
  --status <user>  查看指定用户备份历史
  --list           列出所有已备份用户
  --verify [user]  校验全部或指定用户备份完整性
  --schedules      查看定时备份配置
  --all            批量备份所有托管用户
  -h, --help       显示此帮助
EOF
}

mode="run"
target_user=""
format_arg=""

while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
        rl_usage
        exit 0
        ;;
    --format)
        [[ $# -lt 2 ]] && {
            echo "缺少 --format 参数值" >&2
            exit 2
        }
        format_arg="$2"
        shift 2
        ;;
    --status)
        mode="status"
        if [[ $# -ge 2 && "${2:-}" != -* ]]; then
            target_user="$2"
            shift 2
        else
            shift
        fi
        ;;
    --list)
        mode="list"
        shift
        ;;
    --verify)
        mode="verify"
        if [[ $# -ge 2 && "${2:-}" != -* ]]; then
            target_user="$2"
            shift 2
        else
            shift
        fi
        ;;
    --schedules)
        mode="schedules"
        shift
        ;;
    --all)
        mode="all"
        shift
        ;;
    -*)
        echo "未知选项: $1" >&2
        rl_usage >&2
        exit 2
        ;;
    *)
        if [[ -z "$target_user" ]]; then
            target_user="$1"
        else
            echo "多余参数: $1" >&2
            rl_usage >&2
            exit 2
        fi
        shift
        ;;
    esac
done

cd "$rl_project_root" || exit 1
SCRIPT_DIR="$rl_project_root"
LIB_DIR="$rl_project_root/lib"
source "$rl_project_root/lib/bootstrap.sh"
um_load_profile full
action_register_defaults_once
[[ -n "$format_arg" ]] && export USER_MANAGER_BACKUP_FORMAT="$format_arg" BACKUP_FORMAT="$format_arg"

case "$mode" in
run)
    if [[ -n "$format_arg" ]]; then
        manual_backup_user "$target_user" "$format_arg" || exit $?
    else
        rl_action_run backup.run cli "$target_user" || exit $?
    fi
    ;;
status)
    show_backup_status "$target_user" || exit $?
    ;;
list)
    list_backup_users || exit $?
    ;;
verify)
    verify_all_user_backups "$target_user" || exit $?
    ;;
schedules)
    show_backup_schedules || exit $?
    ;;
all)
    backup_all_users || exit $?
    ;;
esac
