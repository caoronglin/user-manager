#!/bin/bash
# action_registry.sh - TUI/CLI 共用动作表与分发器

declare -p _ACTION_LABEL >/dev/null 2>&1 || declare -Ag _ACTION_LABEL=()
declare -p _ACTION_GROUP >/dev/null 2>&1 || declare -Ag _ACTION_GROUP=()
declare -p _ACTION_HANDLER >/dev/null 2>&1 || declare -Ag _ACTION_HANDLER=()
declare -p _ACTION_REQUIRES >/dev/null 2>&1 || declare -Ag _ACTION_REQUIRES=()
declare -p _ACTION_MODES >/dev/null 2>&1 || declare -Ag _ACTION_MODES=()
declare -p _ACTION_RISK >/dev/null 2>&1 || declare -Ag _ACTION_RISK=()

# ============================================================
# Action CLI 错误码规范
# ============================================================
# 0  = 成功
# 1  = 参数错误 (缺少参数、格式无效、未知模式)
# 2  = 权限错误 (非 root、缺少系统能力)
# 3  = 运行时错误 (用户不存在、备份失败、SMTP 连接失败)
# shellcheck disable=SC2034  # documentation constants; success is implicit return 0
rl_define_error_constant() {
    local rl_name="$1" rl_expected="$2" rl_declaration rl_flags rl_actual

    if rl_declaration="$(declare -p "$rl_name" 2>/dev/null)"; then
        rl_actual="${!rl_name-}"
        rl_flags="${rl_declaration#declare -}"
        rl_flags="${rl_flags%% *}"
        if [[ "$rl_flags" == *r* ]]; then
            if [[ "$rl_actual" != "$rl_expected" ]]; then
                printf '%s: readonly value is %s; expected %s\n' \
                    "$rl_name" "$rl_actual" "$rl_expected" >&2
                return 1
            fi
            return 0
        fi

        printf -v "$rl_name" '%s' "$rl_expected"
        readonly "$rl_name"
        return $?
    fi

    readonly "$rl_name=$rl_expected"
}

rl_define_error_constant RL_ERR_SUCCESS 0 || return $?
rl_define_error_constant RL_ERR_PARAM 1 || return $?
rl_define_error_constant RL_ERR_PERMISSION 2 || return $?
rl_define_error_constant RL_ERR_RUNTIME 3 || return $?

action_registry_reset() {
    _ACTION_LABEL=()
    _ACTION_GROUP=()
    _ACTION_HANDLER=()
    _ACTION_REQUIRES=()
    _ACTION_MODES=()
    _ACTION_RISK=()
    ACTION_DEFAULTS_REGISTERED=0
}

action_register() {
    local id="${1:-}" label="${2:-}" group="${3:-}" handler="${4:-}"
    local requires="${5:-none}" modes="${6:-both}" risk="${7:-safe}"

    if [[ -z "$id" || -z "$label" || -z "$group" || -z "$handler" ]]; then
        printf 'action_register: id/label/group/handler 不能为空\n' >&2
        return 1
    fi

    _ACTION_LABEL["$id"]="$label"
    _ACTION_GROUP["$id"]="$group"
    _ACTION_HANDLER["$id"]="$handler"
    _ACTION_REQUIRES["$id"]="$requires"
    _ACTION_MODES["$id"]="$modes"
    _ACTION_RISK["$id"]="$risk"
}

action_exists() {
    local id="${1:-}"

    [[ -n "$id" ]] || return 1
    [[ -n "${_ACTION_HANDLER[$id]:-}" ]]
}

action_mode_supported() {
    local id="${1:-}" mode="${2:-cli}" modes

    [[ -n "$id" ]] || return 1
    action_exists "$id" || return 1

    modes="${_ACTION_MODES[$id]:-}"

    case "$modes" in
    both | "$mode")
        return 0
        ;;
    esac

    case ",$modes," in
    *,"$mode",*)
        return 0
        ;;
    esac

    return 1
}

action_requirements_met() {
    local id="${1:-}" requires capability

    [[ -n "$id" ]] || return 1
    action_exists "$id" || return 1

    requires="${_ACTION_REQUIRES[$id]:-none}"

    [[ -n "$requires" && "$requires" != "none" ]] || return 0

    local IFS=','
    for capability in $requires; do
        [[ -n "$capability" && "$capability" != "none" ]] || continue
        if ! env_require_capability "$capability"; then
            printf '缺少能力: %s\n' "$capability" >&2
            return 1
        fi
    done

    return 0
}

action_run() {
    local id="${1:-}" mode="${2:-cli}" handler
    local -a args=()

    if (($# > 2)); then
        args=("${@:3}")
    fi

    if ! action_exists "$id"; then
        printf '未知 action: %s\n' "$id" >&2
        return "$RL_ERR_PARAM"
    fi

    if ! action_mode_supported "$id" "$mode"; then
        printf 'action 不支持当前模式: %s mode=%s\n' "$id" "$mode" >&2
        return "$RL_ERR_PARAM"
    fi

    action_requirements_met "$id" || return "$RL_ERR_PERMISSION"

    handler="${_ACTION_HANDLER[$id]}"
    if ! declare -F "$handler" >/dev/null 2>&1; then
        printf 'action handler 不存在: %s -> %s\n' "$id" "$handler" >&2
        return "$RL_ERR_RUNTIME"
    fi

    "$handler" "${args[@]}"
}

rl_action_run() {
    action_run "$@"
}

rl_action_users_create_cli() {
    if (($# < 3)); then
        printf '用法: rl-user-create.sh <用户名> <--password-stdin|密码> <主目录> [--miniforge]\n' >&2
        return "$RL_ERR_PARAM"
    fi

    local rl_username="$1" rl_password="$2" rl_home="$3" rl_install_miniforge="false"
    [[ "${4:-}" == "--miniforge" ]] && rl_install_miniforge="true"

    if [[ "$rl_password" == "--password-stdin" ]]; then
        IFS= read -r rl_password || true
        if [[ -z "$rl_password" ]]; then
            printf '错误: --password-stdin 需要通过标准输入提供非空密码\n' >&2
            return "$RL_ERR_PARAM"
        fi
    fi

    create_user "$rl_username" "$rl_password" "$rl_home" "$rl_install_miniforge"
}

rl_action_users_quota_cli() {
    local rl_mode="${1:-}" rl_username="${2:-}" rl_value="${3:-}" rl_mp="${4:-}"
    if [[ "$rl_mode" == "--health" ]]; then
        if [[ -n "$rl_username" ]]; then
            quota_mount_health "$rl_username"
            return $?
        fi
        local disk_num idx mp failed=0 found=0
        for disk_num in "${ALL_DISKS[@]}"; do
            idx=$(printf '%02d' "$disk_num")
            mp="${DATA_BASE}/data${idx}"
            mountpoint -q "$mp" 2>/dev/null || continue
            # 用赋值而非 ((found += 1))：算术命令在结果为 0 时返回非零，
            # 在 set -e 下会触发 ERR trap。
            found=$((found + 1))
            if ! quota_mount_health "$mp"; then
                failed=$((failed + 1))
            fi
        done
        if ((found == 0)); then
            printf '错误: 未发现已挂载的数据盘，无法检查磁盘配额状态\n' >&2
            return 1
        fi
        printf '汇总: 已检查 %d 个挂载点，失败 %d 个\n' "$found" "$failed"
        if ((failed > 0)); then
            printf '错误: %d 个挂载点中 %d 个配额报告不可读\n' "$found" "$failed" >&2
            return 1
        fi
        return 0
    fi
    [[ -n "$rl_username" ]] || {
        printf '用法: rl-user-quota.sh --get <用户名> | --set <用户名> <配额> [挂载点] | --health [挂载点]\n' >&2
        return "$RL_ERR_PARAM"
    }
    [[ -n "$rl_mp" ]] || rl_mp="$(get_user_mountpoint "$(get_user_home "$rl_username")")"

    case "$rl_mode" in
    --get) get_user_quota_info "$rl_username" "$rl_mp" ;;
    --set)
        local rl_bytes
        rl_bytes="$(parse_quota_input "$rl_value")"
        [[ -n "$rl_bytes" ]] || {
            printf '错误: 无效的配额格式\n' >&2
            return "$RL_ERR_PARAM"
        }
        set_user_quota "$rl_username" "$rl_bytes" "$rl_mp"
        ;;
    *)
        printf '用法: rl-user-quota.sh --get <用户名> | --set <用户名> <配额> [挂载点]\n' >&2
        return "$RL_ERR_PARAM"
        ;;
    esac
}

rl_action_users_resource_cli() {
    local rl_mode="${1:-}" rl_username="${2:-}"
    [[ -n "$rl_username" ]] || {
        printf '用法: rl-user-resource.sh --get <用户名> | --effective <用户名> | --set <用户名> <CPU> <内存> | --runtime-set <用户名> <CPU> <内存> | --runtime-reset <用户名> | --remove <用户名>\n' >&2
        return "$RL_ERR_PARAM"
    }

    case "$rl_mode" in
    --get | --effective | --set | --runtime-set | --runtime-reset | --remove) ;;
    *)
        printf '用法: rl-user-resource.sh --get <用户名> | --effective <用户名> | --set <用户名> <CPU> <内存> | --runtime-set <用户名> <CPU> <内存> | --runtime-reset <用户名> | --remove <用户名>\n' >&2
        return "$RL_ERR_PARAM"
        ;;
    esac

    # 所有分支都需要真实 UID：先解析并校验用户名，
    # 避免裸 `id -u` 错误行外泄，且失败时必须返回非零（否则危险操作假成功）。
    # 按文件头错误码规范，用户不存在属运行时错误（3），不是参数格式错误（1）。
    local rl_uid
    if ! rl_uid="$(id -u "$rl_username" 2>/dev/null)" || [[ -z "$rl_uid" ]]; then
        printf '用户不存在: %s\n' "$rl_username" >&2
        return "$RL_ERR_RUNTIME"
    fi

    case "$rl_mode" in
    --get) get_current_resource_limits "$rl_username" ;;
    --effective) rl_resource_effective_tasks "$rl_username" ;;
    --set) configure_resource_limits "$rl_username" "${3:-}" "${4:-}" ;;
    --runtime-set) rl_resource_apply_runtime_limits "$rl_uid" "${3:-}" "${4:-}" ;;
    --runtime-reset) rl_resource_reset_runtime_limits "$rl_uid" ;;
    --remove) remove_resource_limits "$rl_uid" ;;
    esac
}

rl_action_mail_test_cli() {
    local rl_email="${1:-}"
    [[ -n "$rl_email" ]] || {
        printf '用法: rl-mail-test.sh <收件邮箱>\n' >&2
        return "$RL_ERR_PARAM"
    }
    send_password_email "test" "TEST-PASSWORD" "$rl_email" "SMTP 测试" 1
}

rl_action_backup_run_cli() {
    local rl_username="${1:-}"
    [[ -n "$rl_username" ]] || {
        printf '用法: rl-backup-run.sh <用户名>\n' >&2
        return "$RL_ERR_PARAM"
    }
    manual_backup_user "$rl_username"
}

rl_action_audit_query_cli() {
    audit_query "${1:-}" "${2:-}" "${3:-}"
}

# --- SMB 管理 CLI actions ---
rl_action_smb_list_cli() {
    smb_list_users
}

rl_action_smb_status_cli() {
    smb_show_status
}

rl_action_smb_show_cli() {
    local username="${1:-}"
    [[ -n "$username" ]] || {
        printf '用法: rl-smb-manage.sh show <用户名>\n' >&2
        return "$RL_ERR_PARAM"
    }
    smb_show_user_status "$username"
}

rl_action_smb_password_cli() {
    local username="${1:-}" password="${2:-}"
    [[ -n "$username" ]] || {
        printf '用法: rl-smb-manage.sh password <用户名> [密码]\n' >&2
        return "$RL_ERR_PARAM"
    }
    if [[ -z "$password" ]]; then
        IFS= read -r password || {
            printf '错误: 未提供密码\n' >&2
            return "$RL_ERR_PARAM"
        }
    fi
    smb_set_password "$username" "$password"
}

rl_action_smb_disable_cli() {
    local username="${1:-}"
    [[ -n "$username" ]] || {
        printf '用法: rl-smb-manage.sh disable <用户名>\n' >&2
        return "$RL_ERR_PARAM"
    }
    smb_disable_user "$username"
}

rl_action_smb_enable_cli() {
    local username="${1:-}"
    [[ -n "$username" ]] || {
        printf '用法: rl-smb-manage.sh enable <用户名>\n' >&2
        return "$RL_ERR_PARAM"
    }
    smb_enable_existing_user "$username"
}

rl_action_smb_remove_cli() {
    local username="${1:-}"
    [[ -n "$username" ]] || {
        printf '用法: rl-smb-manage.sh remove <用户名>\n' >&2
        return "$RL_ERR_PARAM"
    }
    smb_delete_user "$username"
}

rl_action_smb_share_list_cli() {
    smb_share_list
}

rl_action_smb_share_add_cli() {
    local name="${1:-}" path="${2:-}" readonly="${3:-no}"
    [[ -n "$name" && -n "$path" ]] || {
        printf '用法: rl-smb-manage.sh share-add <共享名> <路径> [yes|no]\n' >&2
        return "$RL_ERR_PARAM"
    }
    smb_share_add "$name" "$path" "$readonly"
}

rl_action_smb_share_remove_cli() {
    local name="${1:-}"
    [[ -n "$name" ]] || {
        printf '用法: rl-smb-manage.sh share-remove <共享名>\n' >&2
        return "$RL_ERR_PARAM"
    }
    smb_share_remove "$name"
}

rl_action_smb_include_cli() {
    local sub="${1:-}"
    case "$sub" in
    status)
        if smb_include_status; then
            printf '主配置已 include 托管配置: %s\n' "${SMB_SHARES_CONF:-/etc/samba/user-manager-shares.conf}"
        else
            printf '主配置尚未 include 托管配置: %s\n' "${SMB_SHARES_CONF:-/etc/samba/user-manager-shares.conf}"
        fi
        ;;
    ensure)
        smb_ensure_include
        ;;
    *)
        printf '用法: rl-smb-manage.sh include <status|ensure>\n' >&2
        return "$RL_ERR_PARAM"
        ;;
    esac
}

rl_action_user_manage_cli() {
    local sub="${1:-}"
    shift || true
    bash "${SCRIPT_DIR}/scripts/rl-user-manage.sh" "$sub" "$@"
}

rl_action_backup_status_cli() {
    local user="${1:-}"
    if [[ -n "$user" ]]; then
        show_backup_status "$user"
    else
        list_backup_users
    fi
}

rl_action_backup_verify_cli() {
    verify_all_user_backups "${1:-}"
}

rl_action_ssh_guard_cli() {
    local sub="${1:-status}"
    shift || true
    bash "${SCRIPT_DIR}/scripts/rl-ssh-guard.sh" "$sub" "$@"
}

rl_action_ops_doctor_cli() {
    bash "${SCRIPT_DIR}/scripts/rl-doctor.sh" "$@"
}

action_list_by_group() {
    local group="${1:-}" id

    for id in "${!_ACTION_GROUP[@]}"; do
        [[ "${_ACTION_GROUP[$id]}" == "$group" ]] && printf '%s\n' "$id"
    done | sort
}

action_describe() {
    local id="${1:-}"

    action_exists "$id" || return 1

    printf 'id=%s\n' "$id"
    printf 'label=%s\n' "${_ACTION_LABEL[$id]}"
    printf 'group=%s\n' "${_ACTION_GROUP[$id]}"
    printf 'handler=%s\n' "${_ACTION_HANDLER[$id]}"
    printf 'requires=%s\n' "${_ACTION_REQUIRES[$id]}"
    printf 'modes=%s\n' "${_ACTION_MODES[$id]}"
    printf 'risk=%s\n' "${_ACTION_RISK[$id]}"
}

action_register_defaults() {
    action_register "logs.boot" "查看 Boot 日志" "logs" logs_action_boot_cli "journalctl" "both" "safe"
    action_register "logs.failed_services" "列出失败服务" "logs" logs_action_failed_services_cli "systemctl" "both" "safe"
    action_register "logs.service_recent" "查看服务近期日志" "logs" logs_action_service_recent_cli "journalctl" "both" "safe"
    action_register "logs.boot_error_diff" "启动错误对比" "logs" logs_action_boot_error_diff_cli "journalctl" "both" "safe"
    action_register "logs.system_file_tail" "查看系统日志文件" "logs" logs_action_system_file_tail_cli "none" "both" "safe"
    action_register "logs.auth_failures" "查看认证失败" "logs" logs_action_auth_failures_cli "none" "both" "safe"
    action_register "system.timers.list" "列出 systemd timers" "system" systemd_timer_list_timers "systemctl" "both" "safe"
    action_register "system.timers.logs" "查看 timer 日志" "system" systemd_timer_show_logs "journalctl" "both" "safe"
    action_register "host.probe" "查看主机能力" "hosts" host_probe_snapshot_kv "none" "cli" "safe"
    action_register "gpu.summary" "查看 GPU 只读摘要" "hosts" gpu_snapshot_kv "none" "cli" "safe"
    action_register "users.list" "查看托管用户" "users" list_managed_users "none" "both" "safe"
    action_register "users.create" "创建用户" "users" rl_action_users_create_cli "none" "cli" "dangerous"
    action_register "users.info" "查看用户详情" "users" rl_action_user_manage_cli "none" "cli" "safe"
    action_register "users.disable" "停用或挂起用户" "users" rl_action_user_manage_cli "none" "cli" "dangerous"
    action_register "users.enable" "恢复停用用户" "users" rl_action_user_manage_cli "none" "cli" "dangerous"
    action_register "users.passwd" "修改用户密码" "users" rl_action_user_manage_cli "none" "cli" "dangerous"
    action_register "users.delete" "删除用户账户" "users" rl_action_user_manage_cli "none" "cli" "dangerous"
    action_register "users.quota" "用户配额操作" "users" rl_action_users_quota_cli "none" "cli" "dangerous"
    action_register "users.resource" "用户资源限制操作" "users" rl_action_users_resource_cli "none" "cli" "dangerous"
    action_register "mail.test" "发送测试邮件" "mail" rl_action_mail_test_cli "none" "cli" "safe"
    action_register "backup.run" "执行用户备份" "backup" rl_action_backup_run_cli "none" "cli" "dangerous"
    action_register "backup.status" "查看备份状态" "backup" rl_action_backup_status_cli "none" "both" "safe"
    action_register "backup.verify" "校验备份完整性" "backup" rl_action_backup_verify_cli "none" "both" "safe"
    action_register "ssh.guard" "SSH 登录前提示与3次封禁守卫" "security" rl_action_ssh_guard_cli "none" "cli" "safe"
    action_register "ops.doctor" "系统运维健康体检" "system" rl_action_ops_doctor_cli "none" "cli" "safe"
    action_register "audit.query" "查询审计日志" "audit" rl_action_audit_query_cli "none" "cli" "safe"
    action_register "audit.view" "查看审计日志" "audit" view_audit_log "none" "both" "safe"
    action_register "smb.status" "SMB 服务状态" "smb" rl_action_smb_status_cli "none" "both" "safe"
    action_register "smb.list" "列出 SMB 用户" "smb" rl_action_smb_list_cli "none" "both" "safe"
    action_register "smb.show" "查看用户 SMB 状态" "smb" rl_action_smb_show_cli "none" "both" "safe"
    action_register "smb.password" "设置 SMB 密码" "smb" rl_action_smb_password_cli "none" "cli" "dangerous"
    action_register "smb.disable" "禁用 SMB 用户" "smb" rl_action_smb_disable_cli "none" "cli" "dangerous"
    action_register "smb.enable" "启用 SMB 用户" "smb" rl_action_smb_enable_cli "none" "cli" "dangerous"
    action_register "smb.remove" "移除 SMB 用户" "smb" rl_action_smb_remove_cli "none" "cli" "dangerous"
    action_register "smb.shares" "列出 SMB 共享" "smb" rl_action_smb_share_list_cli "none" "both" "safe"
    action_register "smb.share.add" "新增 SMB 共享" "smb" rl_action_smb_share_add_cli "none" "cli" "dangerous"
    action_register "smb.share.remove" "移除 SMB 共享" "smb" rl_action_smb_share_remove_cli "none" "cli" "dangerous"
    action_register "smb.include" "主配置 include 托管配置 (status|ensure)" "smb" rl_action_smb_include_cli "none" "cli" "dangerous"
}

action_register_defaults_once() {
    if [[ "${ACTION_DEFAULTS_REGISTERED:-0}" == "1" ]]; then
        return 0
    fi
    ACTION_DEFAULTS_REGISTERED=1
    action_register_defaults
}
