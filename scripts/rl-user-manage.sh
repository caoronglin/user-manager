#!/bin/bash
# rl-user-manage.sh - 统一非交互用户生命周期运维命令
set -Eeuo pipefail
IFS=$'\n\t'

trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-user-manage.sh <子命令> <用户名> [选项]

子命令:
  info <user>                                   查看用户详细信息（UID/目录/状态/组/备份）
  disable <user> [--reason <原因>] [--expiry <到期日|permanent>]
                                                停用或挂起用户（锁定+nologin+SMB禁用）
  enable <user>                                 恢复停用/挂起用户
  passwd <user> [--random]                      从标准输入读取新密码（或随机生成）并同步修改 Linux/SMB 密码
  delete <user> --yes [--backup]                删除用户（--backup 先做压缩备份再删除）
  -h, --help                                    显示此帮助
EOF
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" || $# -eq 0 ]] && {
    rl_usage
    exit 0
}

subcmd="$1"
shift

[[ $# -ge 1 ]] || {
    echo "缺少用户名参数" >&2
    rl_usage >&2
    exit 2
}
target_user="$1"
shift

cd "$rl_project_root" || exit 1
SCRIPT_DIR="$rl_project_root"
LIB_DIR="$rl_project_root/lib"
source "$rl_project_root/lib/bootstrap.sh"
um_load_profile full

case "$subcmd" in
info)
    require_user "$target_user" || exit $?
    user_home=$(get_user_home "$target_user" || true)
    uid=$(_um_user_uid "$target_user" || echo "-")
    shell=$(_um_user_shell "$target_user" || echo "-")
    groups=$(list_user_groups "$target_user" 2>/dev/null | paste -sd ', ' - || echo "-")
    if is_user_disabled "$target_user"; then
        state="disabled"
    else
        state="active"
    fi
    printf '用户名: %s\nUID: %s\n状态: %s\n主目录: %s\nShell: %s\n用户组: %s\n' \
        "$target_user" "$uid" "$state" "${user_home:--}" "${shell:--}" "${groups:--}"
    if [[ -d "${BACKUP_ROOT}/${target_user}" ]]; then
        bcount=$(_backup_list_points "${BACKUP_ROOT}/${target_user}" | tr -cd '\0' | wc -c)
        printf '备份数: %s\n' "$bcount"
    else
        printf '备份数: 0\n'
    fi
    ;;
disable)
    reason="管理员停用"
    expiry="permanent"
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --reason)
            reason="${2:-}"
            shift 2
            ;;
        --expiry)
            expiry="${2:-permanent}"
            shift 2
            ;;
        *)
            echo "未知参数: $1" >&2
            exit 2
            ;;
        esac
    done
    disable_user_account "$target_user" "$reason" "$expiry" || exit $?
    ;;
enable)
    enable_user_account "$target_user" || exit $?
    ;;
passwd)
    use_random=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --random)
            use_random=1
            shift
            ;;
        *)
            echo "未知参数: $1" >&2
            exit 2
            ;;
        esac
    done
    require_user "$target_user" || exit $?
    new_pass=""
    if ((use_random == 1)); then
        new_pass=$(get_random_password) || exit $?
    else
        IFS= read -r new_pass || true
        [[ -n "$new_pass" ]] || {
            echo "错误: 请通过 stdin 传入新密码，或使用 --random" >&2
            exit 2
        }
    fi
    printf '%s:%s\n' "$target_user" "$new_pass" | priv_chpasswd || exit $?
    if command -v pdbedit >/dev/null 2>&1 && declare -F smb_set_password >/dev/null 2>&1; then
        smb_set_password "$target_user" "$new_pass" 2>/dev/null || msg_warn "Linux 密码已修改，SMB 密码同步跳过"
    fi
    record_user_event "$target_user" "passwd" "CLI 密码更新" "" "" "" || true
    echo "已更新用户 $target_user 密码"
    if ((use_random == 1)); then
        echo "已安全生成新密码（请通过安全渠道分发）"
    fi
    ;;
delete)
    confirm_yes=0
    do_backup=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --yes | -y)
            confirm_yes=1
            shift
            ;;
        --backup)
            do_backup=1
            shift
            ;;
        *)
            echo "未知参数: $1" >&2
            exit 2
            ;;
        esac
    done
    ((confirm_yes == 1)) || {
        audit_risk_rejected user.delete account "$target_user" DENIED denied || true
        echo "安全拒绝: 非交互删除用户必须显式传递 --yes" >&2
        exit 2
    }
    require_user "$target_user" || exit $?
    if ((do_backup == 1)); then
        manual_backup_user "$target_user" || {
            echo "安全中止: 删除前备份失败，未删除用户 $target_user" >&2
            exit 1
        }
    fi
    UM_RISK_CONFIRMATION=explicit delete_user "$target_user" || exit $?
    record_user_event "$target_user" "delete" "CLI 删除" "" "" "" || true
    echo "已删除用户: $target_user"
    ;;
*)
    echo "未知子命令: $subcmd" >&2
    rl_usage >&2
    exit 2
    ;;
esac
