#!/bin/bash
# resource_core.sh - 资源配额管理模块 v6.0
# 提供 CPU/内存配额管理（systemd cgroup + ulimit）

# ============================================================
# ulimit 常量定义
# ============================================================

# 资源限制类型映射

# 标准 ulimit 资源类型
readonly ULIMIT_TYPES=(
    "core"    # 核心文件大小
    "data"    # 数据段大小
    "fsize"   # 文件大小
    "memlock" # 锁定内存
    "nofile"  # 打开文件数
    "nproc"   # 进程数
    "rss"     # 驻留集大小
    "stack"   # 栈大小
    "cpu"     # CPU 时间
)

# ============================================================
# ulimit 查询和设置函数
# ============================================================

# 以指定用户身份执行命令（最小权限封装）
# 用法：as_user <username> <command> [args...]
# 使用受控 sudo -u 切换到已存在用户，不暴露通用 priv_sudo trampoline。
as_user() {
    local username="$1"
    shift

    # 验证参数
    [[ -z "$username" ]] && {
        msg_err "as_user: 用户名不能为空"
        return 1
    }
    if [[ "${username,,}" == "root" || "$username" == "0" ]]; then
        msg_err "as_user: 禁止切换为 root 提权"
        return 1
    fi
    if ! (
        LC_ALL=C
        [[ "$username" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,30}$ ]]
    ); then
        msg_err "as_user: 非法用户名: $username"
        return 1
    fi
    [[ $# -eq 0 ]] && {
        msg_err "as_user: 命令不能为空"
        return 1
    }
    if [[ "$1" == -* ]]; then
        msg_err "as_user: 拒绝以选项作为命令名: $1"
        return 1
    fi

    # 检查用户是否存在
    if ! id "$username" &>/dev/null; then
        msg_err "as_user: 用户不存在: $username"
        return 1
    fi

    # 执行命令（-- 阻止参数被 sudo 当作选项解析）
    if command -v sudo &>/dev/null; then
        if [[ "${SUDO_NONINTERACTIVE:-0}" == "1" ]]; then
            sudo -n -u "$username" -- "$@" 2>&1
        else
            sudo -u "$username" -- "$@" 2>&1
        fi
    elif is_root && command -v runuser &>/dev/null; then
        runuser -u "$username" -- "$@" 2>&1
    else
        msg_err "as_user: 无法切换到用户 $username 执行命令"
        return 1
    fi
}

# 将资源名称映射到 ulimit 选项字母
# 标准映射：nofile->n, nproc->u, stack->s, cpu->t, etc.
_ulimit_opt_from_resource() {
    local resource="$1"
    case "$resource" in
    core) echo "c" ;;
    data) echo "d" ;;
    fsize) echo "f" ;;
    memlock) echo "l" ;;
    nofile) echo "n" ;;
    nproc) echo "u" ;;
    rss) echo "m" ;;
    stack) echo "s" ;;
    cpu) echo "t" ;;
    *) echo "n" ;; # 默认使用 nofile (n)
    esac
}

# 获取指定用户的 ulimit 值（修复版）
get_user_ulimit() {
    local username="$1"
    local resource="${2:-nofile}"
    local limit_type="${3:-soft}"

    # 验证用户存在
    if ! id "$username" &>/dev/null; then
        msg_err "用户不存在: $username"
        return 1
    fi

    # 将资源名称映射到 ulimit 选项字母
    local opt
    opt=$(_ulimit_opt_from_resource "$resource")

    # 构建 ulimit 命令
    local cmd="ulimit -${opt}"
    [[ "$limit_type" == "hard" ]] && cmd="ulimit -H -${opt}"

    # 使用最小权限封装执行（替代直接 sudo -u）
    local result
    result=$(as_user "$username" bash -c "$cmd" 2>&1) || {
        msg_err "获取 ulimit 失败: $result"
        return 1
    }

    echo "$result"
}

# PAM limits.d 使用四列格式: domain type item value。
# 固定系统路径由单一函数提供，测试通过覆盖该函数避免触碰宿主机。
rl_resource_ulimit_file() {
    local username="${1:-}"
    [[ "$username" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*[$]?$ ]] || return 1
    printf '/etc/security/limits.d/90-user-manager-%s.conf\n' "$username"
}

rl_resource_ulimit_valid() {
    local resource="$1" value="$2" allowed
    for allowed in "${ULIMIT_TYPES[@]}"; do
        if [[ "$resource" == "$allowed" ]]; then
            [[ "$value" == "unlimited" || "$value" =~ ^[0-9]{1,15}$ ]]
            return $?
        fi
    done
    return 1
}

# Current process limits are inherited by child jobs, not by other login sessions.
resource_session_ulimits() {
    printf '当前进程的软/硬资源限制（仅当前会话继承，不代表其他用户或计算节点）\n'
    ulimit -Sa
    ulimit -Ha
}

resource_session_ulimit_plan() {
    local resource="${1:-}" soft="${2:-}" hard="${3:-}" flag current
    case "$resource" in
    core) flag=c ;; data) flag=d ;; fsize) flag=f ;; memlock) flag=l ;;
    nofile) flag=n ;; nproc) flag=u ;; rss) flag=m ;; stack) flag=s ;; cpu) flag=t ;;
    *)
        printf '不支持的资源类型\n' >&2
        return 2
        ;;
    esac
    rl_resource_ulimit_valid "$resource" "$soft" && rl_resource_ulimit_valid "$resource" "$hard" || return 2
    local soft_num=-1 hard_num=-1 current_num=-1
    [[ "$soft" == unlimited ]] || soft_num=$((10#$soft))
    [[ "$hard" == unlimited ]] || hard_num=$((10#$hard))
    if ((hard_num >= 0 && (soft_num < 0 || soft_num > hard_num))); then
        printf '软限制不能超过硬限制\n' >&2
        return 2
    fi
    current=$(ulimit -H "-$flag") || return 1
    [[ "$current" == unlimited ]] || current_num=$((10#$current))
    if ((current_num >= 0 && (hard_num < 0 || hard_num > current_num))); then
        printf '超过当前硬限制 %s；普通用户无法提高，请联系 HPC 管理员。\n' "$current" >&2
        return 1
    fi
    printf '当前硬限制: %s\n' "$current"
    printf '在作业脚本（或登录 Shell）内执行以下命令；建议只改变软限制：\n'
    printf 'ulimit -S -%s %s\n' "$flag" "$soft"
    if [[ "$hard" != "$current" ]]; then
        printf '# 可选：仅在独立子 Shell / 作业中降低硬限制（之后无法自行提高）\n'
        printf 'ulimit -H -%s %s\n' "$flag" "$hard"
    fi
    printf '此预览未修改任何配置。PAM 全局/组/用户规则需管理员；Slurm 作业还受调度器与 cgroup 限制。\n'
}

# 设置指定用户的 ulimit 值（需重新登录，PAM 会话才会生效）。
set_user_ulimit() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk resource.ulimit account "${1:-}" unknown _risk_impl_set_user_ulimit "$@"
    else
        _risk_impl_set_user_ulimit "$@"
    fi
}

_risk_impl_set_user_ulimit() {
    local username="${1:-}" resource="${2:-}" soft_limit="${3:-}" hard_limit="${4:-${3:-}}"
    local limits_file existing_config rendered_config

    if ! id "$username" &>/dev/null; then
        msg_err "用户不存在: $username"
        return 1
    fi
    if ! rl_resource_ulimit_valid "$resource" "$soft_limit" ||
        ! rl_resource_ulimit_valid "$resource" "$hard_limit"; then
        msg_err "资源类型或限额无效"
        return 1
    fi
    if [[ "$soft_limit" == unlimited && "$hard_limit" != unlimited ]]; then
        msg_err "软限制不能超过硬限制"
        return 1
    fi
    # 仅两个数值都有限额时比较，避免 Bash 将巨大用户输入当作算术表达式。
    if [[ "$soft_limit" =~ ^[0-9]+$ && "$hard_limit" =~ ^[0-9]+$ ]]; then
        if ((10#$soft_limit > 10#$hard_limit)); then
            msg_err "软限制不能超过硬限制"
            return 1
        fi
    fi

    limits_file="$(rl_resource_ulimit_file "$username")" || return 1
    existing_config=""
    if [[ -e "$limits_file" ]]; then
        [[ -f "$limits_file" && ! -L "$limits_file" ]] || return 1
        # 清理同一资源的现行四列记录及旧版生成的错误三列记录。
        existing_config=$(awk -v user="$username" -v item="$resource" '
            /^# user-manager: PAM limits for / { next }
            $1 == user && (($2 == "soft" || $2 == "hard") && $3 == item ||
                           $3 == item && ($2 ~ /^[0-9]+$/ || $2 == "unlimited")) { next }
            { print }
        ' "$limits_file") || return 1
    fi

    rendered_config=$(
        printf '%s\n' "# user-manager: PAM limits for $username"
        [[ -z "$existing_config" ]] || printf '%s\n' "$existing_config"
        printf '%s soft %s %s\n' "$username" "$resource" "$soft_limit"
        printf '%s hard %s %s\n' "$username" "$resource" "$hard_limit"
    ) || return 1

    printf '%s\n' "$rendered_config" |
        write_privileged_text_file "$limits_file" "0644" "root:root" || return 1
    msg_ok "ulimit 已设置: $username - $resource (soft: $soft_limit, hard: $hard_limit)"
    msg_warn "用户需要重新登录才能生效"
}

# 删除指定资源的 PAM limits 配置；不影响其他资源。
remove_user_ulimit() {
    local username="${1:-}" resource="${2:-}" limits_file filtered_config
    limits_file="$(rl_resource_ulimit_file "$username")" || return 1
    if [[ -n "$resource" ]] && ! rl_resource_ulimit_valid "$resource" "0"; then
        msg_err "不支持的资源类型: $resource"
        return 1
    fi
    if [[ ! -e "$limits_file" ]]; then
        msg_info "用户 $username 没有 ulimit 配置"
        return 0
    fi
    [[ -f "$limits_file" && ! -L "$limits_file" ]] || return 1

    if [[ -n "$resource" ]]; then
        filtered_config=$(awk -v user="$username" -v item="$resource" '
            $1 == user && (($2 == "soft" || $2 == "hard") && $3 == item ||
                           $3 == item && ($2 ~ /^[0-9]+$/ || $2 == "unlimited")) { next }
            { print }
        ' "$limits_file") || return 1
        if printf '%s\n' "$filtered_config" | awk '
            NF > 0 && $1 !~ /^#/ { found = 1 } END { exit !found }
        '; then
            printf '%s\n' "$filtered_config" |
                write_privileged_text_file "$limits_file" "0644" "root:root" || return 1
        else
            priv_rm -f "$limits_file" || return 1
        fi
        msg_ok "已移除资源 $resource 的 ulimit 配置"
    else
        priv_rm -f "$limits_file" || return 1
        msg_ok "已移除用户 $username 的所有 ulimit 配置"
    fi
}

# 显示用户的所有 ulimit 设置
show_user_ulimits() {
    local username="$1"

    if ! id "$username" &>/dev/null; then
        msg_err "用户不存在: $username"
        return 1
    fi

    draw_header "用户 $username 的 ulimit 设置"

    printf "  ${C_BOLD}${C_WHITE}%-18s %-18s %-18s${C_RESET}\n" \
        "资源类型" "软限制" "硬限制"
    draw_line 60

    local resource
    for resource in "${ULIMIT_TYPES[@]}"; do
        local soft_val hard_val

        soft_val=$(get_user_ulimit "$username" "$resource" "soft" 2>/dev/null || echo "N/A")
        hard_val=$(get_user_ulimit "$username" "$resource" "hard" 2>/dev/null || echo "N/A")

        # 格式化显示
        if [[ "$soft_val" == "unlimited" || "$soft_val" == "N/A" ]]; then
            display_soft="${C_DIM}$soft_val${C_RESET}"
        else
            display_soft="${C_RESET}$soft_val${C_RESET}"
        fi

        if [[ "$hard_val" == "unlimited" || "$hard_val" == "N/A" ]]; then
            display_hard="${C_DIM}$hard_val${C_RESET}"
        else
            display_hard="${C_RESET}$hard_val${C_RESET}"
        fi

        printf "  %-18s %b %b\n" "$resource" "$display_soft" "$display_hard"
    done

    echo ""

    # 显示 limits.d 配置
    local limits_file
    limits_file="$(rl_resource_ulimit_file "$username")" || return 1
    if [[ -f "$limits_file" ]]; then
        msg_info "limits.d 配置文件内容:"
        echo "${C_DIM}"
        cat "$limits_file" | sed 's/^/  /'
        echo "${C_RESET}"
    fi

    return 0
}

# 显示所有用户的 ulimit 概览
show_all_ulimits_overview() {
    draw_header "所有用户的 ulimit 概览"

    local managed_users=()
    mapfile -t managed_users < <(get_managed_usernames 2>/dev/null)

    if ((${#managed_users[@]} == 0)); then
        msg_info "暂无托管用户"
        return 0
    fi

    printf "  ${C_BOLD}${C_WHITE}%-18s %-15s %-15s %-15s${C_RESET}\n" \
        "用户名" "打开文件数" "进程数" "配置状态"
    draw_line 70

    local username
    for username in "${managed_users[@]}"; do
        local nofile nproc config_status

        nofile=$(get_user_ulimit "$username" "nofile" "soft" 2>/dev/null || echo "?")
        nproc=$(get_user_ulimit "$username" "nproc" "soft" 2>/dev/null || echo "?")

        if [[ -f "/etc/security/limits.d/90-user-manager-${username}.conf" ]]; then
            config_status="${C_BGREEN}已配置${C_RESET}"
        else
            config_status="${C_DIM}默认${C_RESET}"
        fi

        printf "  %-18s %-15s %-15s %b\n" "$username" "$nofile" "$nproc" "$config_status"
    done

    echo ""
    msg_info "共 ${#managed_users[@]} 个用户"

    return 0
}

# ============================================================
# 进程资源查看函数
# ============================================================

# 显示用户的进程资源使用情况
show_user_process_resources() {
    local username="$1"

    if ! id "$username" &>/dev/null; then
        msg_err "用户不存在: $username"
        return 1
    fi

    draw_header "用户 $username 的进程资源使用情况"

    # 获取进程信息
    local ps_output
    ps_output=$(ps -u "$username" -o pid,pcpu,pmem,nlwp,comm --sort=-pcpu 2>/dev/null | head -20)

    if [[ -z "$ps_output" ]]; then
        msg_info "该用户没有运行中的进程"
        return 0
    fi

    printf "  ${C_BOLD}${C_WHITE}%-8s %-8s %-8s %-8s %s${C_RESET}\n" \
        "PID" "CPU%" "MEM%" "线程" "命令"
    draw_line 60

    echo "$ps_output" | tail -n +2 | while IFS=' ' read -r pid pcpu pmem nlwp comm; do
        printf "  %-8s %-8s %-8s %-8s %s\n" "$pid" "$pcpu" "$pmem" "$nlwp" "$comm"
    done

    echo ""

    # 汇总信息
    local total_procs total_threads
    total_procs=$(ps -u "$username" --no-headers 2>/dev/null | wc -l)
    total_threads=$(ps -u "$username" -o nlwp --no-headers 2>/dev/null | awk '{sum+=$1} END {print sum}')

    msg_info "进程总数: ${C_RESET}${total_procs}${C_RESET}  线程总数: ${C_RESET}${total_threads}${C_RESET}"

    return 0
}

# 查询用户 slice 的实际任务上限；只读，不向 systemd 写入配置。
# TasksMax 是本 slice 的属性，EffectiveTasksMax 才是继承上级后的有效上限。
rl_resource_effective_tasks() {
    local username="${1:-}" uid unit result
    [[ -n "$username" ]] || return 1
    uid=$(id -u "$username" 2>/dev/null) || {
        msg_err "用户不存在: $username"
        return 1
    }
    unit="user-${uid}.slice"
    result=$(systemctl show "$unit" -p LoadState -p TasksMax -p EffectiveTasksMax -p TasksCurrent 2>&1) || {
        msg_err "无法读取用户 slice: $unit"
        return 1
    }
    printf 'username=%s\nunit=%s\n%s\n' "$username" "$unit" "$result"
}

# ============================================================
# 查询资源限制
# ============================================================

# 获取当前资源限制（通过 systemd cgroup v2 slice drop-in 配置）
rl_resource_unit_base() {
    printf '%s\n' "${USER_MANAGER_RESOURCE_LIMIT_UNIT_BASE:-${RL_RESOURCE_LIMIT_UNIT_BASE:-/etc/systemd/system}}"
}

rl_resource_slice_dir() {
    local rl_uid="$1"
    printf '%s/user-%s.slice.d\n' "$(rl_resource_unit_base)" "$rl_uid"
}

rl_resource_config_file() {
    local rl_uid="$1"
    printf '%s/%s\n' "$(rl_resource_slice_dir "$rl_uid")" "${RESOURCE_LIMIT_FILENAME:-90-user-manager-limits.conf}"
}

rl_resource_user_slice_unit() {
    local rl_uid="$1"
    [[ "$rl_uid" =~ ^[0-9]+$ ]] || return 1
    printf 'user-%s.slice\n' "$rl_uid"
}

# systemd.resource-control(5) cgroup v2 参数严格校验，防止 drop-in 指令注入与非法配置
_rl_resource_valid_cpu_quota() {
    local val="${1:-}"
    [[ -z "$val" ]] && return 0
    [[ "$val" =~ ^[0-9]+(\.[0-9]+)?%$ ]] || return 1
    [[ ! "$val" =~ ^0+(\.0+)?%$ ]]
}

_rl_resource_valid_memory_spec() {
    local val="${1:-}"
    [[ -z "$val" || "$val" == "infinity" ]] && return 0
    [[ "$val" =~ ^[1-9][0-9]*([KMGTP])?$ || "$val" =~ ^[0-9]+(\.[0-9]+)?%$ ]]
}

_rl_resource_valid_tasks_max() {
    local val="${1:-}"
    [[ -z "$val" || "$val" == "infinity" ]] && return 0
    [[ "$val" =~ ^[1-9][0-9]*$ || "$val" =~ ^[0-9]+(\.[0-9]+)?%$ ]]
}

_rl_resource_valid_io_bandwidth() {
    local val="${1:-}"
    [[ -z "$val" ]] && return 0
    [[ "$val" != *$'\n'* && "$val" != *$'\r'* && "$val" != *".."* ]] || return 1
    [[ "$val" =~ ^/[a-zA-Z0-9_./-]+[[:space:]]+[1-9][0-9]*[KMGTP]?$ ]]
}

_rl_resource_validate_all_specs() {
    local cpu="${1:-}" mem="${2:-}" mem_high="${3:-}" tasks="${4:-}" io_r="${5:-}" io_w="${6:-}"
    if ! _rl_resource_valid_cpu_quota "$cpu"; then
        msg_err "无效的 CPUQuota 参数（示例: 50%, 150%）: $cpu"
        return 1
    fi
    if ! _rl_resource_valid_memory_spec "$mem"; then
        msg_err "无效的 MemoryMax 参数（示例: 8G, 512M, infinity）: $mem"
        return 1
    fi
    if ! _rl_resource_valid_memory_spec "$mem_high"; then
        msg_err "无效的 MemoryHigh 参数: $mem_high"
        return 1
    fi
    if ! _rl_resource_valid_tasks_max "$tasks"; then
        msg_err "无效的 TasksMax 参数: $tasks"
        return 1
    fi
    if ! _rl_resource_valid_io_bandwidth "$io_r"; then
        msg_err "无效的 IOReadBandwidthMax 参数: $io_r"
        return 1
    fi
    if ! _rl_resource_valid_io_bandwidth "$io_w"; then
        msg_err "无效的 IOWriteBandwidthMax 参数: $io_w"
        return 1
    fi
    return 0
}

rl_resource_apply_runtime_limits() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk resource.limit.runtime account "${1:-}" unknown _risk_impl_rl_resource_apply_runtime_limits "$@"
    else
        _risk_impl_rl_resource_apply_runtime_limits "$@"
    fi
}

_risk_impl_rl_resource_apply_runtime_limits() {
    local rl_uid="$1" rl_cpu_quota="${2:-}" rl_memory_limit="${3:-}"
    local rl_unit
    rl_unit="$(rl_resource_user_slice_unit "$rl_uid")" || return 1

    local rl_memory_high rl_tasks_max rl_io_read_bandwidth_max rl_io_write_bandwidth_max
    rl_memory_high="${USER_MANAGER_RESOURCE_MEMORY_HIGH:-${RL_RESOURCE_MEMORY_HIGH:-}}"
    rl_tasks_max="${USER_MANAGER_RESOURCE_TASKS_MAX:-${RL_RESOURCE_TASKS_MAX:-4096}}"
    rl_io_read_bandwidth_max="${USER_MANAGER_RESOURCE_IO_READ_BANDWIDTH_MAX:-${RL_RESOURCE_IO_READ_BANDWIDTH_MAX:-}}"
    rl_io_write_bandwidth_max="${USER_MANAGER_RESOURCE_IO_WRITE_BANDWIDTH_MAX:-${RL_RESOURCE_IO_WRITE_BANDWIDTH_MAX:-}}"

    _rl_resource_validate_all_specs "$rl_cpu_quota" "$rl_memory_limit" "$rl_memory_high" "$rl_tasks_max" "$rl_io_read_bandwidth_max" "$rl_io_write_bandwidth_max" || return 1

    local -a rl_properties=(
        "CPUAccounting=yes"
        "MemoryAccounting=yes"
        "TasksAccounting=yes"
    )
    [[ -n "$rl_cpu_quota" ]] && rl_properties+=("CPUQuota=$rl_cpu_quota")
    [[ -n "$rl_memory_high" ]] && rl_properties+=("MemoryHigh=$rl_memory_high")
    [[ -n "$rl_memory_limit" ]] && rl_properties+=("MemoryMax=$rl_memory_limit")
    [[ -n "$rl_tasks_max" ]] && rl_properties+=("TasksMax=$rl_tasks_max")
    if [[ -n "$rl_io_read_bandwidth_max" || -n "$rl_io_write_bandwidth_max" ]]; then
        rl_properties+=("IOAccounting=yes")
        [[ -n "$rl_io_read_bandwidth_max" ]] && rl_properties+=("IOReadBandwidthMax=$rl_io_read_bandwidth_max")
        [[ -n "$rl_io_write_bandwidth_max" ]] && rl_properties+=("IOWriteBandwidthMax=$rl_io_write_bandwidth_max")
    fi

    if priv_systemctl set-property --runtime "$rl_unit" "${rl_properties[@]}"; then
        declare -F audit_success >/dev/null 2>&1 &&
            audit_success "RESOURCE_SET_PROPERTY" "$rl_unit" "runtime ${rl_properties[*]}" || true
        return 0
    else
        # $? 必须在本分支内取值：if 条件为假且无 else 时 if 复合命令状态为 0，
        # 在 if 之后取 $? 会把失败的 systemctl 当成功返回（危险操作假成功）。
        local rl_rc=$?
        declare -F audit_failure >/dev/null 2>&1 &&
            audit_failure "RESOURCE_SET_PROPERTY" "$rl_unit" "runtime apply failed rc=$rl_rc ${rl_properties[*]}" || true
        return "$rl_rc"
    fi
}

rl_resource_reset_runtime_limits() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk resource.limit.reset account "${1:-}" unknown _risk_impl_rl_resource_reset_runtime_limits "$@"
    else
        _risk_impl_rl_resource_reset_runtime_limits "$@"
    fi
}

_risk_impl_rl_resource_reset_runtime_limits() {
    local rl_uid="$1"
    local rl_unit
    rl_unit="$(rl_resource_user_slice_unit "$rl_uid")" || return 1

    local -a rl_properties=(
        "CPUQuota="
        "MemoryHigh=infinity"
        "MemoryMax=infinity"
        "TasksMax=infinity"
        "IOReadBandwidthMax="
        "IOWriteBandwidthMax="
    )

    if priv_systemctl set-property --runtime "$rl_unit" "${rl_properties[@]}"; then
        declare -F audit_success >/dev/null 2>&1 &&
            audit_success "RESOURCE_RESET_PROPERTY" "$rl_unit" "runtime ${rl_properties[*]}" || true
        return 0
    else
        # 同上：$? 只在 else 分支内取，避免把失败的 systemctl 当成功。
        local rl_rc=$?
        declare -F audit_failure >/dev/null 2>&1 &&
            audit_failure "RESOURCE_RESET_PROPERTY" "$rl_unit" "runtime reset failed rc=$rl_rc ${rl_properties[*]}" || true
        return "$rl_rc"
    fi
}

get_current_resource_limits() {
    local username="$1"
    local uid config_file
    uid=$(id -u "$username" 2>/dev/null) || return 1
    config_file="$(rl_resource_config_file "$uid")"

    if [[ -f "$config_file" ]]; then
        local cpu memory
        cpu=$(awk -F= '/^CPUQuota=/ {print $2}' "$config_file")
        memory=$(awk -F= '/^MemoryMax=/ {print $2}' "$config_file")
        printf '%s:%s\n' "${cpu:-}" "${memory:-}"
    else
        printf ':\n'
    fi
}

# ============================================================
# 配置资源限制
# ============================================================

configure_resource_limits() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk resource.limit account "${1:-}" unknown _risk_impl_configure_resource_limits "$@"
    else
        _risk_impl_configure_resource_limits "$@"
    fi
}

_risk_impl_configure_resource_limits() {
    local username="$1" cpu_quota="$2" memory_limit="$3"
    local uid unit_dir config_file

    uid=$(id -u "$username" 2>/dev/null) || {
        msg_err "无法获取用户 $username 的 UID"
        return 1
    }

    unit_dir="$(rl_resource_slice_dir "$uid")"
    config_file="$(rl_resource_config_file "$uid")"

    if [[ -z "$cpu_quota" && -z "$memory_limit" ]]; then
        remove_resource_limits "$uid"
        return 0
    fi

    priv_mkdir -p "$unit_dir" || {
        msg_err "无法创建配置目录: $unit_dir"
        return 1
    }

    local rl_memory_high rl_tasks_max rl_io_read_bandwidth_max rl_io_write_bandwidth_max
    rl_memory_high="${USER_MANAGER_RESOURCE_MEMORY_HIGH:-${RL_RESOURCE_MEMORY_HIGH:-}}"
    rl_tasks_max="${USER_MANAGER_RESOURCE_TASKS_MAX:-${RL_RESOURCE_TASKS_MAX:-4096}}"
    rl_io_read_bandwidth_max="${USER_MANAGER_RESOURCE_IO_READ_BANDWIDTH_MAX:-${RL_RESOURCE_IO_READ_BANDWIDTH_MAX:-}}"
    rl_io_write_bandwidth_max="${USER_MANAGER_RESOURCE_IO_WRITE_BANDWIDTH_MAX:-${RL_RESOURCE_IO_WRITE_BANDWIDTH_MAX:-}}"

    _rl_resource_validate_all_specs "$cpu_quota" "$memory_limit" "$rl_memory_high" "$rl_tasks_max" "$rl_io_read_bandwidth_max" "$rl_io_write_bandwidth_max" || return 1

    if ! {
        echo "[Slice]"
        echo "CPUAccounting=yes"
        [[ -n "$cpu_quota" ]] && echo "CPUQuota=$cpu_quota"
        echo "MemoryAccounting=yes"
        [[ -n "$rl_memory_high" ]] && echo "MemoryHigh=$rl_memory_high"
        [[ -n "$memory_limit" ]] && echo "MemoryMax=$memory_limit"
        echo "TasksAccounting=yes"
        [[ -n "$rl_tasks_max" ]] && echo "TasksMax=$rl_tasks_max"
        if [[ -n "$rl_io_read_bandwidth_max" || -n "$rl_io_write_bandwidth_max" ]]; then
            echo "IOAccounting=yes"
            [[ -n "$rl_io_read_bandwidth_max" ]] && echo "IOReadBandwidthMax=$rl_io_read_bandwidth_max"
            [[ -n "$rl_io_write_bandwidth_max" ]] && echo "IOWriteBandwidthMax=$rl_io_write_bandwidth_max"
        fi
    } | write_privileged_text_file "$config_file" "0644" "root:root"; then
        msg_err "无法写入配置文件: $config_file"
        return 1
    fi

    priv_systemctl daemon-reload 2>/dev/null || true
    if ! rl_resource_apply_runtime_limits "$uid" "$cpu_quota" "$memory_limit" >/dev/null 2>&1; then
        msg_warn "运行时资源限制未立即生效，已保留持久配置；用户下次登录或 slice 重建后生效"
    fi

    msg_ok "资源限制已配置: ${C_BOLD}$username${C_RESET}"
    [[ -n "$cpu_quota" ]] && msg_step "CPU 配额: ${C_RESET}$cpu_quota${C_RESET}"
    [[ -n "$memory_limit" ]] && msg_step "内存限制: ${C_RESET}$memory_limit${C_RESET}"

    return 0
}

# ============================================================
# 移除资源限制
# ============================================================

remove_resource_limits() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk resource.limit.remove account "${1:-}" unknown _risk_impl_remove_resource_limits "$@"
    else
        _risk_impl_remove_resource_limits "$@"
    fi
}

_risk_impl_remove_resource_limits() {
    local uid="$1"
    local unit_dir
    local config_file
    unit_dir="$(rl_resource_slice_dir "$uid")"
    config_file="$(rl_resource_config_file "$uid")"

    if [[ -f "$config_file" ]]; then
        priv_rm -f "$config_file"
        if [[ -d "$unit_dir" ]]; then
            local remaining
            remaining=$(find "$unit_dir" -mindepth 1 2>/dev/null | head -1)
            if [[ -z "$remaining" ]]; then
                priv_rmdir "$unit_dir" 2>/dev/null || true
            fi
        fi
        priv_systemctl daemon-reload 2>/dev/null || true
        rl_resource_reset_runtime_limits "$uid" >/dev/null 2>&1 || true
        msg_ok "已移除 UID=$uid 的资源限制"
    fi
    return 0
}

# ============================================================
# 资源概览（彩色表格）
# ============================================================

show_resource_overview() {
    draw_header "资源限制概览"

    local managed_users=()
    mapfile -t managed_users < <(get_managed_usernames)

    if ((${#managed_users[@]} == 0)); then
        msg_info "暂无托管用户"
        return 0
    fi

    printf "  ${C_BOLD}${C_WHITE}%-18s %-12s %-12s %-8s${C_RESET}\n" \
        "用户名" "CPU 配额" "内存限制" "状态"
    draw_line 52

    local configured=0
    for username in "${managed_users[@]}"; do
        local limits
        limits=$(get_current_resource_limits "$username" 2>/dev/null)

        local cpu="${limits%%:*}"
        local memory="${limits#*:}"

        local status_badge
        if [[ -n "$cpu" || -n "$memory" ]]; then
            status_badge="${C_BGREEN}已配置${C_RESET}"
            ((configured += 1))
        else
            status_badge="${C_DIM}未设置${C_RESET}"
        fi

        printf "  %-18s " "$username"
        if [[ -n "$cpu" ]]; then
            printf "${C_RESET}%-12s${C_RESET} " "$cpu"
        else
            printf "${C_DIM}%-12s${C_RESET} " "-"
        fi
        if [[ -n "$memory" ]]; then
            printf "${C_RESET}%-12s${C_RESET} " "$memory"
        else
            printf "${C_DIM}%-12s${C_RESET} " "-"
        fi
        echo -e "$status_badge"
    done

    echo ""
    msg_info "共 ${#managed_users[@]} 个用户，${configured} 个已配置资源限制"
}

# 列出 Linux 组成员（stub 用 getent group）
rl_resource_list_group_members() {
    local rl_group="$1"
    if [[ -z "$rl_group" ]]; then
        return 1
    fi
    getent group "$rl_group" 2>/dev/null | cut -d: -f4 | tr ',' '\n' | sort -u
}

# 对组成员逐个写入资源限制配置
# 用法：rl_resource_policy_apply_group <groupname> <cpu_quota> <memory_limit>
rl_resource_policy_apply_group() {
    local rl_group="$1"
    local rl_cpu="$2"
    local rl_memory="$3"
    if [[ -z "$rl_group" || -z "$rl_cpu" || -z "$rl_memory" ]]; then
        msg_err "rl_resource_policy_apply_group: 参数不足"
        return 1
    fi
    local rl_members
    rl_members="$(rl_resource_list_group_members "$rl_group")"
    if [[ -z "$rl_members" ]]; then
        msg_warn "组 $rl_group 没有成员"
        return 1
    fi
    local rl_applied=0
    local rl_uid
    local rl_user
    while IFS= read -r rl_user; do
        [[ -z "$rl_user" ]] && continue
        rl_uid=$(id -u "$rl_user" 2>/dev/null || echo "")
        if [[ -n "$rl_uid" ]]; then
            configure_resource_limits "$rl_user" "$rl_cpu" "$rl_memory"
            ((rl_applied++))
        fi
    done <<<"$rl_members"
    msg_ok "已为组 $rl_group 的 $rl_applied 个成员应用资源配置"
    return 0
}

# 移除组内所有成员的资源限制配置
rl_resource_policy_remove_group() {
    local rl_group="$1"
    if [[ -z "$rl_group" ]]; then
        msg_err "rl_resource_policy_remove_group: 组名不能为空"
        return 1
    fi
    local rl_members
    rl_members="$(rl_resource_list_group_members "$rl_group")"
    local rl_removed=0
    local rl_user
    while IFS= read -r rl_user; do
        [[ -z "$rl_user" ]] && continue
        local rl_uid
        rl_uid=$(id -u "$rl_user" 2>/dev/null || echo "")
        if [[ -n "$rl_uid" ]]; then
            remove_resource_limits "$rl_uid"
            ((rl_removed++))
        fi
    done <<<"$rl_members"
    msg_ok "已移除组 $rl_group 的 $rl_removed 个成员资源配置"
    return 0
}
