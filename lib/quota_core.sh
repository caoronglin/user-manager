#!/bin/bash
# quota_core.sh - 配额管理核心模块 v5.0
# 提供磁盘配额查询、设置、统计、可视化功能

# ---------------------------------------------------------------------------
#  get_user_mountpoint  —— 根据 home 目录路径匹配最长前缀的 /mnt/dataXX
# ---------------------------------------------------------------------------
get_user_mountpoint() {
    local home="$1"
    [[ -z "$home" ]] && return 1

    local matched_mp=""
    local disk_num idx mp_candidate
    for disk_num in "${ALL_DISKS[@]}"; do
        idx=$(printf "%02d" "$disk_num")
        mp_candidate="${DATA_BASE}/data${idx}"
        if [[ "$home" == "${mp_candidate}"/* || "$home" == "$mp_candidate" ]]; then
            if ((${#mp_candidate} > ${#matched_mp})); then
                matched_mp="$mp_candidate"
            fi
        fi
    done

    if [[ -n "$matched_mp" ]]; then
        echo "$matched_mp"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
#  collect_quota_users  —— 解析 repquota 输出，返回有配额条目的用户名列表
# ---------------------------------------------------------------------------
collect_quota_users() {
    local mp="$1"
    [[ -z "$mp" ]] && return 1

    # 按数据行中的 quota 标志解析，不依赖英文/中文标题及固定行数。
    # quota-tools 格式：username -- used soft hard ...（超限标志可为 +）。
    priv_repquota -u "$mp" 2>/dev/null | awk '
        $1 ~ /^[a-zA-Z_][a-zA-Z0-9_.-]*$/ &&
        $2 ~ /^[+-][+-]$/ && $3 ~ /^[0-9]+$/ &&
        $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ { print $1 }
    ' || true
}

# ---------------------------------------------------------------------------
#  get_managed_usernames  —— 汇总所有磁盘上有配额的合法用户（跳过 root/dell）
#  支持缓存机制，TTL 为 5 分钟
# ---------------------------------------------------------------------------
get_managed_usernames() {
    local current_time
    current_time=$(date +%s)

    # 检查缓存是否有效
    if [[ -n "$USERNAMES_CACHE" ]] &&
        [[ $((current_time - USERNAMES_CACHE_TIME)) -lt $USERNAMES_CACHE_TTL ]]; then
        echo "$USERNAMES_CACHE"
        return 0
    fi

    # 缓存失效，重新查询
    local -A users_seen=()
    local disk_num idx mp candidate home

    for disk_num in "${ALL_DISKS[@]}"; do
        idx=$(printf "%02d" "$disk_num")
        mp="${DATA_BASE}/data${idx}"
        mountpoint -q "$mp" 2>/dev/null || continue

        while IFS= read -r candidate; do
            [[ -z "$candidate" ]] && continue
            [[ "$candidate" == "root" || "$candidate" == "dell" ]] && continue
            [[ "$candidate" =~ $USERNAME_PATTERN ]] && users_seen["$candidate"]=1
        done < <(collect_quota_users "$mp")
    done

    # 配额数据只是账户属性，不能作为唯一发现机制。
    # 将系统账户表中主目录位于受管挂载的数据用户加入候选，
    # 避免 quota-tools 报错或新用户尚未分配配额时从 Web/备份中消失。
    local userhome uid
    while IFS=: read -r candidate _ uid _ _ userhome _; do
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        ((uid >= 1000)) || continue
        [[ "$candidate" == "root" || "$candidate" == "dell" ]] && continue
        [[ "$candidate" =~ $USERNAME_PATTERN ]] || continue
        for disk_num in "${ALL_DISKS[@]}"; do
            idx=$(printf "%02d" "$disk_num")
            mp="${DATA_BASE}/data${idx}"
            if [[ "$userhome" == "$mp/"* ]]; then
                users_seen["$candidate"]=1
                break
            fi
        done
    done < <(getent passwd 2>/dev/null)

    # 构建结果并更新缓存（按行输出，兼容 mapfile 调用方）
    local -a result_list=()
    for candidate in "${!users_seen[@]}"; do
        if getent passwd "$candidate" >/dev/null 2>&1; then
            home=$(get_user_home "$candidate")
            if [[ "$home" =~ ^${DATA_BASE}/data[0-9]{2}/ ]]; then
                result_list+=("$candidate")
            fi
        fi
    done

    local sorted_result=""
    if ((${#result_list[@]} > 0)); then
        sorted_result=$(printf '%s\n' "${result_list[@]}" | sort)
    fi

    # 更新缓存
    USERNAMES_CACHE="$sorted_result"
    USERNAMES_CACHE_TIME=$current_time

    if [[ -n "$sorted_result" ]]; then
        printf '%s\n' "$sorted_result"
    fi
}

# ---------------------------------------------------------------------------
#  get_user_quota_info  —— 获取用户在指定挂载点的已用/限额字节数
#  输出格式: "used_bytes:limit_bytes"
# ---------------------------------------------------------------------------
get_user_quota_info() {
    local username="$1"
    local mp="$2"
    [[ -z "$username" || -z "$mp" ]] && {
        echo "0:0"
        return 1
    }

    local used_kb="" limit_kb="" device quota_output repquota_output quota_line
    # quota -u 提供本地挂载的按设备查询；精确匹配设备/挂载点，
    # 避免将 /dev/sdf 误匹配到 /dev/sdf1 或把路径中的 . 作为正则。
    if command -v quota &>/dev/null; then
        device=$(findmnt -n -M "$mp" -o SOURCE 2>/dev/null || true)
        if [[ -n "$device" ]]; then
            quota_output=$(priv_quota -u "$username" 2>/dev/null || true)
            quota_line=$(printf '%s\n' "$quota_output" | awk -v dev="$device" -v mount="$mp" '
                ($1 == dev || $1 == mount) && $2 ~ /^[0-9]+\*?$/ && $4 ~ /^[0-9]+$/ {
                    b = $2; sub(/\*$/, "", b); print b, $4; exit
                }
                ($1 == dev || $1 == mount) && NF == 1 {
                    pending = 1; next
                }
                pending && $1 ~ /^[0-9]+\*?$/ && $3 ~ /^[0-9]+$/ {
                    b = $1; sub(/\*$/, "", b); print b, $3; exit
                }
                { pending = 0 }
            ')
            if [[ -n "$quota_line" ]]; then
                IFS=' ' read -r used_kb limit_kb <<<"$quota_line"
            fi
        fi
    fi

    # 回退到 repquota：兼容 Ubuntu 26.04 本地化表头及 ext4 内置 quota。
    # 只接受严格的数字列，不把解析失败的文本转换成 0。
    if [[ ! "$used_kb" =~ ^[0-9]+$ || ! "$limit_kb" =~ ^[0-9]+$ ]]; then
        local repquota_rc=0
        repquota_output=$(priv_repquota -u "$mp" 2>/dev/null) || repquota_rc=$?
        quota_line=$(printf '%s\n' "$repquota_output" | awk -v user="$username" '
            $1 == user && $2 ~ /^[+-][+-]$/ &&
            $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ {
                print $3, $5; exit
            }
        ')
        if [[ -n "$quota_line" ]]; then
            # 部分 quota-tools 版本会因无关 tmpfs 挂载警告返回非零，
            # 但目标用户的数值报告仍是可用的。
            IFS=' ' read -r used_kb limit_kb <<<"$quota_line"
        elif ((repquota_rc != 0)); then
            msg_err "无法读取挂载点 $mp 的配额报告"
            return 1
        elif [[ "$repquota_output" == *"***"* ]] && {
            [[ "$repquota_output" == *"Block limits"* && "$repquota_output" == *"File limits"* ]] ||
                [[ "$repquota_output" == *"块限制"* && "$repquota_output" == *"文件限制"* ]]
        }; then
            # 确实成功收到目标挂载点的完整报告，但没有用户记录。
            used_kb=0
            limit_kb=0
        else
            msg_err "目标挂载点配额报告为空或格式异常: $mp"
            return 1
        fi
    fi

    # ── 转换 KB → 字节 ──
    local used_bytes=0 limit_bytes=0
    [[ "$used_kb" =~ ^[0-9]+$ ]] && used_bytes=$((used_kb * 1024))
    [[ "$limit_kb" =~ ^[0-9]+$ ]] && limit_bytes=$((limit_kb * 1024))

    echo "${used_bytes}:${limit_bytes}"
    return 0
}

# ---------------------------------------------------------------------------
#  set_user_quota  —— 设置用户磁盘配额（软 = 硬，inode 不限）
# ---------------------------------------------------------------------------
set_user_quota() {
    local username="${1:-}"
    local quota_bytes="${2:-}"
    local mp="${3:-}"

    # 参数验证
    if [[ -z "$username" ]]; then
        msg_err "用户名不能为空"
        return 1
    fi
    if [[ -z "$quota_bytes" ]] || ! [[ "$quota_bytes" =~ ^[0-9]+$ ]] || ((quota_bytes <= 0)); then
        msg_err "配额值无效: ${quota_bytes:-<空>}"
        return 1
    fi
    if [[ -z "$mp" ]]; then
        msg_err "挂载点不能为空"
        return 1
    fi
    if ! mountpoint -q "$mp" 2>/dev/null; then
        msg_err "挂载点 ${C_BOLD}${mp}${C_RESET} 未挂载"
        return 1
    fi
    if ! id "$username" &>/dev/null; then
        msg_err "用户 ${C_BOLD}${username}${C_RESET} 不存在"
        return 1
    fi

    local quota_kb=$(((quota_bytes + 1023) / 1024))
    local human_size
    human_size=$(bytes_to_human "$quota_bytes")

    msg_step "设置配额: ${C_BOLD}${username}${C_RESET} → ${C_RESET}${human_size}${C_RESET}  (${mp})"

    local result
    if result=$(priv_setquota -u "$username" "$quota_kb" "$quota_kb" 0 0 "$mp" 2>&1); then
        msg_ok "配额已生效: ${C_BOLD}${username}${C_RESET} = ${C_BGREEN}${human_size}${C_RESET}"
        if declare -F send_quota_hard_limit_email >/dev/null 2>&1 && declare -F get_user_email >/dev/null 2>&1; then
            local email
            email=$(get_user_email "$username" 2>/dev/null || true)
            if [[ -n "$email" ]]; then
                send_quota_hard_limit_email "$username" "$email" "$human_size" "system" >/dev/null 2>&1 ||
                    msg_warn "配额已生效，但硬配额通知发送失败"
            fi
        fi
        return 0
    else
        msg_err "配额设置失败: ${result}"
        if [[ "$result" =~ Quota\ not\ enabled|not\ found ]]; then
            msg_warn "提示: 挂载点 ${mp} 可能未启用配额系统"
            msg_warn "请检查: mount | grep ${mp}"
        fi
        return 1
    fi
}

# ---------------------------------------------------------------------------
#  _quota_stdout_is_tty  —— 检测 stdout 是否为 TTY（支持强制覆盖）
# ---------------------------------------------------------------------------
_quota_stdout_is_tty() {
    [[ "${USER_MANAGER_FORCE_TTY:-0}" == "1" ]] && return 0
    [[ -t 1 ]]
}

# ---------------------------------------------------------------------------
#  show_disk_usage_warnings  —— 磁盘使用率超阈值时显示彩色告警条
# ---------------------------------------------------------------------------
show_disk_usage_warnings() {
    local warning_found=false
    local disk_num idx mp usage_pct
    local interactive=false
    if _quota_stdout_is_tty; then
        interactive=true
    fi

    local rl_warn_icon="⚠"
    if [[ "${TUI_HAS_UTF8:-true}" == "false" ]]; then
        rl_warn_icon="[!]"
    fi

    for disk_num in "${ALL_DISKS[@]}"; do
        idx=$(printf "%02d" "$disk_num")
        mp="${DATA_BASE}/data${idx}"
        mountpoint -q "$mp" 2>/dev/null || continue

        usage_pct=$(df "$mp" | awk 'NR==2 {gsub(/%/,""); print $5}')
        [[ "$usage_pct" =~ ^[0-9]+$ ]] || continue

        if ((usage_pct > DISK_WARNING_THRESHOLD)); then
            if ! $warning_found; then
                echo ""
                if $interactive; then
                    msg_warn "${C_BOLD}磁盘使用率告警${C_RESET}  (阈值 ${DISK_WARNING_THRESHOLD}%)"
                    draw_line 50
                else
                    printf 'WARNING disk usage above threshold (%s%%)\n' "$DISK_WARNING_THRESHOLD"
                fi
                warning_found=true
            fi

            if $interactive; then
                local color
                color=$(get_usage_color "$usage_pct")
                printf "  %s%s%s  data%s  " "$C_BRED" "$rl_warn_icon" "$C_RESET" "$idx"
                draw_usage_bar "$usage_pct" 20
                printf "  ${color}> %s%%${C_RESET}\n" "$DISK_WARNING_THRESHOLD"
            else
                printf 'WARNING data%s %s%% > %s%%\n' "$idx" "$usage_pct" "$DISK_WARNING_THRESHOLD"
            fi
        fi
    done

    $warning_found && echo ""
    return 0
}

# ---------------------------------------------------------------------------
#  show_disk_overview  —— 全部数据磁盘使用概览（彩色表格 + 进度条 + 状态徽章）
# ---------------------------------------------------------------------------
show_disk_overview() {
    draw_header "📊 数据磁盘使用概览"

    # 表头
    printf "  ${C_BOLD}${C_WHITE}%-8s  %-12s  %-12s  %-12s  %-24s  %s${C_RESET}\n" \
        "磁盘" "总容量" "已用" "可用" "使用率" "状态"
    draw_line 50

    local disk_num idx mp
    local total_size_sum=0 used_sum=0 avail_sum=0
    local disk_count=0

    local -a _show_targets=()
    local _seen_mps="|"
    for disk_num in "${ALL_DISKS[@]}"; do
        idx=$(printf "%02d" "$disk_num")
        mp="${DATA_BASE}/data${idx}"
        if mountpoint -q "$mp" 2>/dev/null; then
            _show_targets+=("data${idx}:${mp}")
            _seen_mps+="${mp}|"
        fi
    done
    if [[ "$_seen_mps" != *"|/|"*"*" ]]; then
        _show_targets+=("root:/")
        _seen_mps+="/|"
    fi
    while IFS=$'\t' read -r _fs_type _fs_mp; do
        [[ -n "$_fs_mp" && "$_seen_mps" != *"|${_fs_mp}|"* ]] || continue
        case "$_fs_type" in
        tmpfs | devtmpfs | squashfs | overlay | proc | sysfs | cgroup* | efivarfs | fuse.portal | devpts | mqueue | hugetlbfs | securityfs | debugfs | tracefs | pstore | binfmt_misc | configfs | autofs)
            continue
            ;;
        esac
        case "$_fs_mp" in
        /boot* | /proc* | /sys* | /dev* | /run* | /snap/*) continue ;;
        esac
        local _lbl
        _lbl="$(basename "$_fs_mp")"
        [[ -z "$_lbl" || "$_lbl" == "/" ]] && _lbl="root"
        _show_targets+=("${_lbl}:${_fs_mp}")
        _seen_mps+="${_fs_mp}|"
    done < <(df -PT 2>/dev/null | awk 'NR>1 {print $2 "\t" $7}')

    local _item _label
    for _item in "${_show_targets[@]}"; do
        _label="${_item%%:*}"
        mp="${_item#*:}"

        local df_line
        df_line=$(df -B1 "$mp" 2>/dev/null | awk 'NR==2 {print $2, $3, $4, $5}' || true)
        [[ -z "$df_line" ]] && continue

        local total_bytes used_bytes avail_bytes pct_str
        IFS=' ' read -r total_bytes used_bytes avail_bytes pct_str <<<"$df_line"
        local pct=${pct_str//%/}
        [[ "$pct" =~ ^[0-9]+$ ]] || pct=0

        total_size_sum=$((total_size_sum + total_bytes))
        used_sum=$((used_sum + used_bytes))
        avail_sum=$((avail_sum + avail_bytes))
        disk_count=$((disk_count + 1))

        local total_h used_h avail_h
        total_h=$(bytes_to_human "$total_bytes")
        used_h=$(bytes_to_human "$used_bytes")
        avail_h=$(bytes_to_human "$avail_bytes")

        # 状态徽章
        local badge
        if ((pct >= 95)); then
            badge="${C_BG_RED}${C_WHITE} 危险 ${C_RESET}"
        elif ((pct >= DISK_WARNING_THRESHOLD)); then
            badge="${C_BG_YELLOW}${C_BOLD} 警告 ${C_RESET}"
        elif ((pct >= 70)); then
            badge="${C_RESET}正常${C_RESET}"
        else
            badge="${C_BGREEN}良好${C_RESET}"
        fi

        local color
        color=$(get_usage_color "$pct")
        printf "  ${C_BOLD}%-8s${C_RESET}  %-12s  ${color}%-12s${C_RESET}  ${C_BGREEN}%-12s${C_RESET}  " \
            "$_label" "$total_h" "$used_h" "$avail_h"
        draw_usage_bar "$pct" 16
        printf "  %b\n" "$badge"
    done

    draw_line 50

    # 汇总行
    if ((disk_count > 0)); then
        local total_h_sum used_h_sum avail_h_sum overall_pct=0
        total_h_sum=$(bytes_to_human "$total_size_sum")
        used_h_sum=$(bytes_to_human "$used_sum")
        avail_h_sum=$(bytes_to_human "$avail_sum")
        ((total_size_sum > 0)) && overall_pct=$((used_sum * 100 / total_size_sum))

        local sum_color badge
        sum_color=$(get_usage_color "$overall_pct")
        printf "  ${C_BOLD}${C_WHITE}合计%-4s${C_RESET}  %-12s  ${sum_color}%-12s${C_RESET}  ${C_BGREEN}%-12s${C_RESET}  " \
            "" "$total_h_sum" "$used_h_sum" "$avail_h_sum"
        draw_usage_bar "$overall_pct" 16
        # 重新计算汇总行的状态徽章
        if ((overall_pct >= 95)); then
            badge="${C_BG_RED}${C_WHITE} 危险 ${C_RESET}"
        elif ((overall_pct >= DISK_WARNING_THRESHOLD)); then
            badge="${C_BG_YELLOW}${C_BOLD} 警告 ${C_RESET}"
        elif ((overall_pct >= 70)); then
            badge="${C_RESET}正常${C_RESET}"
        else
            badge="${C_BGREEN}良好${C_RESET}"
        fi
        printf "  %b\n" "$badge"
    fi

    echo ""
}

# ---------------------------------------------------------------------------
#  get_all_quota_usage  —— 获取所有用户的配额使用情况
#  输出格式: username:used_bytes:limit_bytes (每行一个用户)
# ---------------------------------------------------------------------------
get_all_quota_usage() {
    local username mp quota_info

    while IFS= read -r username; do
        [[ -z "$username" ]] && continue
        mp=$(get_user_mountpoint "$(get_user_home "$username")") || continue
        quota_info=$(get_user_quota_info "$username" "$mp")
        echo "${username}:${quota_info}"
    done < <(get_managed_usernames)
}

# 只读诊断：查看精确挂载点及 quota-tools 报告可用性。
# 不运行 quotaon/quotacheck、不修改 fstab，不假设 ext4 内置配额需要 aquota.* 文件。
quota_mount_health() {
    local mp="${1:-}" source fstype options quota_user quota_group
    if [[ -z "$mp" ]] || ! mountpoint -q "$mp" 2>/dev/null; then
        msg_err "挂载点无效或未挂载: $mp"
        return 1
    fi
    local mount_info
    mount_info=$(findmnt -n -M "$mp" -o SOURCE,FSTYPE,OPTIONS 2>/dev/null) || {
        msg_err "无法读取挂载信息: $mp"
        return 1
    }
    IFS=' ' read -r source fstype options <<<"$mount_info"
    [[ -n "$source" && -n "$fstype" ]] || return 1
    quota_user="unavailable"
    quota_group="unavailable"
    local output rc type status
    for type in u g; do
        rc=0
        output=$(priv_repquota "-$type" "$mp" 2>/dev/null) || rc=$?
        status="unavailable"
        if ((rc == 0)); then
            status="readable"
        elif [[ "$output" == *"***"* ]] && {
            [[ "$output" == *"Block limits"* && "$output" == *"File limits"* ]] ||
                [[ "$output" == *"块限制"* && "$output" == *"文件限制"* ]]
        }; then
            # 非零退出码可能来自无关 tmpfs 警告，但不忽略它。
            status="readable-with-warning"
        fi
        if [[ "$type" == u ]]; then
            quota_user="$status"
        else
            quota_group="$status"
        fi
    done
    printf 'mount=%s\nsource=%s\nfilesystem=%s\noptions=%s\nuser_report=%s\ngroup_report=%s\n' \
        "$mp" "$source" "$fstype" "$options" "$quota_user" "$quota_group"
    [[ "$quota_user" != "unavailable" && "$quota_group" != "unavailable" ]]
}

# 设置组磁盘配额
rl_quota_set_group() {
    local rl_group="${1:-}"
    local rl_bytes="${2:-}"
    local rl_mp="${3:-/home}"
    if [[ -z "$rl_group" || -z "$rl_bytes" ]]; then
        msg_err "rl_quota_set_group: 组名和限额不能为空"
        return 1
    fi
    if [[ ! "$rl_group" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ || "$rl_group" == *".."* ]]; then
        msg_err "rl_quota_set_group: 非法组名: $rl_group"
        return 1
    fi
    if ! [[ "$rl_bytes" =~ ^[0-9]+$ ]] || ((rl_bytes <= 0)); then
        msg_err "rl_quota_set_group: 限额必须为正字节数字"
        return 1
    fi

    local rl_kb=$(((rl_bytes + 1023) / 1024))

    rl_priv_setquota -g "$rl_group" "$rl_kb" "$rl_kb" 0 0 "$rl_mp"
}

# 查询组磁盘配额
rl_quota_get_group() {
    local rl_group="${1:-}"
    local rl_mp="${2:-/home}"
    if [[ -z "$rl_group" ]]; then
        msg_err "rl_quota_get_group: 组名不能为空"
        return 1
    fi
    if [[ ! "$rl_group" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ || "$rl_group" == *".."* ]]; then
        msg_err "rl_quota_get_group: 非法组名: $rl_group"
        return 1
    fi
    rl_priv_repquota -g "$rl_mp" | awk -v grp="$rl_group" '$1 == grp { print; found = 1 } END { exit !found }'
}

# ---------------------------------------------------------------------------
#  get_user_dual_usage  —— 双维度账号配额统计：配额计费(UID归属) vs 目录实际占用(含异属主)
#  输出格式: quota_used:quota_limit:actual_bytes:foreign_bytes:home_dir:mountpoint
# ---------------------------------------------------------------------------
get_user_dual_usage() {
    local username="${1:-}"
    local home_dir="${2:-}"
    local mp="${3:-}"

    if [[ -z "$username" || ! "$username" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,30}$ ]]; then
        msg_err "get_user_dual_usage: 非法用户名: $username"
        return 1
    fi

    if [[ -z "$home_dir" ]]; then
        home_dir="$(getent passwd "$username" 2>/dev/null | cut -d: -f6 || true)"
    fi
    if [[ -z "$mp" && -n "$home_dir" ]]; then
        mp="$(df -P "$home_dir" 2>/dev/null | awk 'NR==2 {print $6}' || true)"
    fi

    local quota_used=0 quota_limit=0
    if [[ -n "$mp" ]]; then
        local qinfo=""
        qinfo="$(get_user_quota_info "$username" "$mp" 2>/dev/null || echo "0:0")"
        local qu="${qinfo%%:*}" ql="${qinfo#*:}"
        [[ "$qu" =~ ^[0-9]+$ ]] && quota_used="$qu"
        [[ "$ql" =~ ^[0-9]+$ ]] && quota_limit="$ql"
    fi

    local actual_bytes=0 foreign_bytes=0
    if [[ -n "$home_dir" && -d "$home_dir" ]]; then
        local du_kb
        du_kb="$(du -sk "$home_dir" 2>/dev/null | awk 'NR==1 {print $1}' || echo 0)"
        [[ "$du_kb" =~ ^[0-9]+$ ]] && actual_bytes=$((du_kb * 1024))

        # 统计位于该用户目录内但属主不属于该用户的异属主文件体积（如 root/docker/协作目录）
        local foreign_sum
        foreign_sum="$(find "$home_dir" -maxdepth 6 -xdev -type f ! -user "$username" -printf '%s
' 2>/dev/null | awk '{sum += $1} END {print sum + 0}' || echo 0)"
        [[ "$foreign_sum" =~ ^[0-9]+$ ]] && foreign_bytes="$foreign_sum"
        if ((foreign_bytes == 0 && actual_bytes > quota_used && quota_used > 0)); then
            foreign_bytes=$((actual_bytes - quota_used))
        fi
    fi

    printf '%s:%s:%s:%s:%s:%s
' "$quota_used" "$quota_limit" "$actual_bytes" "$foreign_bytes" "${home_dir:-unknown}" "${mp:-unknown}"
    return 0
}

# ---------------------------------------------------------------------------
#  get_storage_overview_tsv  —— 结构化磁盘容量与配额健康 TSV（供 TUI 进度条可视化）
#  列: label	mountpoint	state	total_bytes	used_bytes	avail_bytes	pct	quota_state
# ---------------------------------------------------------------------------
get_storage_overview_tsv() {
    local -a targets=()
    local disk_num idx mp _seen_mps="|"
    for disk_num in "${ALL_DISKS[@]}"; do
        idx=$(printf "%02d" "$disk_num")
        mp="${DATA_BASE:-/mnt}/data${idx}"
        if mountpoint -q "$mp" 2>/dev/null; then
            targets+=("data${idx}:${mp}")
            _seen_mps+="${mp}|"
        fi
    done
    targets+=("root:/")
    _seen_mps+="/|"
    while IFS=$'\t' read -r _fs_type _fs_mp; do
        [[ -n "$_fs_mp" && "$_seen_mps" != *"|${_fs_mp}|"* ]] || continue
        case "$_fs_type" in
        tmpfs | devtmpfs | squashfs | overlay | proc | sysfs | cgroup* | efivarfs | fuse.portal | devpts | mqueue | hugetlbfs | securityfs | debugfs | tracefs | pstore | binfmt_misc | configfs | autofs)
            continue
            ;;
        esac
        case "$_fs_mp" in
        /boot* | /proc* | /sys* | /dev* | /run* | /snap/* | /etc/*) continue ;;
        esac
        local _lbl
        _lbl="$(basename "$_fs_mp")"
        [[ -z "$_lbl" || "$_lbl" == "/" ]] && _lbl="root"
        targets+=("${_lbl}:${_fs_mp}")
        _seen_mps+="${_fs_mp}|"
    done < <(df -PT 2>/dev/null | awk 'NR>1 {print $2 "\t" $7}')

    local item label total used avail pct qstate line
    for item in "${targets[@]}"; do
        label="${item%%:*}"
        mp="${item#*:}"
        if ! mountpoint -q "$mp" 2>/dev/null && [[ "$mp" != "/" ]]; then
            printf '%s	%s	unmounted	0	0	0	0	none
' "$label" "$mp"
            continue
        fi
        line="$(df -B1 -P "$mp" 2>/dev/null | awk 'NR==2 {gsub(/%/, "", $5); print $2, $3, $4, $5}' || true)"
        if [[ -z "$line" ]]; then
            printf '%s	%s	error	0	0	0	0	unknown
' "$label" "$mp"
            continue
        fi
        IFS=' ' read -r total used avail pct <<<"$line"
        qstate="readonly-unavail"
        if [[ "$mp" != "/" ]] && declare -F quota_mount_health >/dev/null 2>&1; then
            if quota_mount_health "$mp" >/dev/null 2>&1; then
                qstate="active"
            fi
        elif [[ "$mp" == "/" ]]; then
            qstate="system"
        fi
        printf '%s	%s	mounted	%s	%s	%s	%s	%s
' "$label" "$mp" "${total:-0}" "${used:-0}" "${avail:-0}" "${pct:-0}" "$qstate"
    done
}
