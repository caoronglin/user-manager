#!/bin/bash
# system_core.sh - 系统维护与监控模块 v0.2.1
# 提供系统信息、内存信息、日志分析、崩溃诊断、资源监控等功能

_um_system_core_source_optional() {
    local module="$1"
    local module_dir="${LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
    local module_path="$module_dir/$module"

    if [[ -f "$module_path" ]]; then
        # shellcheck disable=SC1090
        source "$module_path"
    fi
}

# 聚合 Ubuntu/systemd 管理模块，供菜单复用。
if [[ -z "${USER_MANAGER_UBUNTU_MAINTENANCE_LOADED:-}" ]]; then
    _um_system_core_source_optional "ubuntu_maintenance_core.sh"
fi

if ! declare -F journalctl_show_boot_logs >/dev/null 2>&1; then
    _um_system_core_source_optional "journalctl_core.sh"
fi

if ! declare -F security_baseline_sshd_summary >/dev/null 2>&1; then
    _um_system_core_source_optional "security_baseline_core.sh"
fi

if ! declare -F show_network_stack_panel >/dev/null 2>&1; then
    _um_system_core_source_optional "network_stack_core.sh"
fi

if ! declare -F systemd_timer_install_profile >/dev/null 2>&1; then
    _um_system_core_source_optional "systemd_timer_core.sh"
fi

# ============================================================
# 系统信息显示
# ============================================================

# 显示系统信息
show_system_info() {
    draw_header "系统信息概览"

    local system_vendor product_name bios_version os_release kernel cmdline init_system boot_mode suspend_modes

    system_vendor=$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || echo "N/A")
    product_name=$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || echo "N/A")
    bios_version=$(cat /sys/devices/virtual/dmi/id/bios_version 2>/dev/null || echo "N/A")

    if [[ -f /etc/os-release ]]; then
        os_release=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2);print $2}' /etc/os-release)
    else
        os_release="N/A"
    fi

    kernel=$(uname -r 2>/dev/null || echo "N/A")
    cmdline=$(cat /proc/cmdline 2>/dev/null || echo "N/A")
    init_system=$(ps -p 1 -o comm= 2>/dev/null || echo "N/A")

    if [[ -d /sys/firmware/efi ]]; then
        boot_mode="UEFI"
    else
        boot_mode="Legacy BIOS"
    fi

    suspend_modes=$(cat /sys/power/mem_sleep 2>/dev/null || echo "N/A")

    draw_info_card "系统:" "${system_vendor} ${product_name}" "$C_BOLD"
    draw_info_card "BIOS:" "$bios_version" "$C_BOLD"
    draw_info_card "操作系统:" "${os_release:-N/A}"
    draw_info_card "内核版本:" "$kernel"
    draw_info_card "启动参数:" "$cmdline"
    draw_info_card "Init系统:" "$init_system"
    draw_info_card "启动模式:" "$boot_mode"
    draw_info_card "休眠模式:" "${suspend_modes}"

    echo ""
}

# ============================================================
# 内存信息显示 (dmidecode)
# ============================================================

# 显示内存信息
show_memory_info() {
    draw_header "内存信息"

    # 检查 dmidecode 是否可用
    if ! command -v dmidecode &>/dev/null; then
        msg_warn "未检测到 dmidecode"
        if confirm_action "是否安装 dmidecode？" "Y"; then
            priv_apt_get update || return 1
            priv_apt_get install -y dmidecode || return 1
            msg_ok "dmidecode 安装完成"
        else
            msg_info "已取消安装"
            return 0
        fi
    fi

    msg_step "正在获取内存信息..."
    echo ""

    # 获取内存信息
    local mem_info
    mem_info=$(priv_exec dmidecode -t memory 2>/dev/null | grep -i -E "Size:|Locator:|Speed:|Manufacturer:|Type:|Part Number:" || echo "")

    if [[ -z "$mem_info" ]]; then
        msg_warn "无法获取内存信息，可能需要 root 权限"
        return 1
    fi

    # 解析并格式化显示
    local current_device=""
    local device_num=0
    local -A device_info

    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*$ ]]; then
            # 空行表示新设备
            if [[ -n "$current_device" ]] && [[ -n "${device_info[size]:-}" ]]; then
                ((device_num++))
                echo -e "  ${C_RESET}━━━ 内存设备 #$device_num ━━━${C_RESET}"
                draw_info_card "大小:" "${device_info[size]:-N/A}" "$C_BOLD"
                draw_info_card "定位器:" "${device_info[locator]:-N/A}"
                draw_info_card "类型:" "${device_info[type]:-N/A}"
                draw_info_card "速度:" "${device_info[speed]:-N/A}"
                draw_info_card "制造商:" "${device_info[manufacturer]:-N/A}"
                draw_info_card "部件号:" "${device_info[part]:-N/A}"
                echo ""
            fi
            current_device=""
            device_info=()
        elif [[ "$line" =~ Size:[[:space:]]*(.*) ]]; then
            device_info[size]="${BASH_REMATCH[1]}"
            current_device="active"
        elif [[ "$line" =~ Locator:[[:space:]]*(.*) ]]; then
            device_info[locator]="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ Speed:[[:space:]]*(.*) ]]; then
            device_info[speed]="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ Manufacturer:[[:space:]]*(.*) ]]; then
            device_info[manufacturer]="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ Type:[[:space:]]*(.*) ]]; then
            device_info[type]="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ "Part Number:"[[:space:]]*(.*) ]]; then
            device_info[part]="${BASH_REMATCH[1]}"
        fi
    done <<<"$mem_info"

    # 处理最后一个设备
    if [[ -n "$current_device" ]] && [[ -n "${device_info[size]:-}" ]]; then
        ((device_num++))
        echo -e "  ${C_RESET}━━━ 内存设备 #$device_num ━━━${C_RESET}"
        draw_info_card "大小:" "${device_info[size]:-N/A}" "$C_BOLD"
        draw_info_card "定位器:" "${device_info[locator]:-N/A}"
        draw_info_card "类型:" "${device_info[type]:-N/A}"
        draw_info_card "速度:" "${device_info[speed]:-N/A}"
        draw_info_card "制造商:" "${device_info[manufacturer]:-N/A}"
        draw_info_card "部件号:" "${device_info[part]:-N/A}"
        echo ""
    fi

    # 显示系统内存概览
    echo -e "  ${C_RESET}━━━ 系统内存概览 ━━━${C_RESET}"
    local total_mem free_mem used_mem
    total_mem=$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/{print $2}')
    used_mem=$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/{print $3}')
    free_mem=$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/{print $4}')

    draw_info_card "总内存:" "$total_mem" "$C_BGREEN"
    draw_info_card "已使用:" "$used_mem"
    draw_info_card "可用:" "$free_mem"

    # 显示 Swap 信息
    local swap_total swap_used swap_free
    swap_total=$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $2}')
    swap_used=$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $3}')
    swap_free=$(LC_ALL=C free -h 2>/dev/null | awk '/^Swap:/{print $4}')

    if [[ "$swap_total" != "0B" ]] && [[ -n "$swap_total" ]]; then
        draw_info_card "Swap总量:" "$swap_total"
        draw_info_card "Swap已用:" "$swap_used"
        draw_info_card "Swap可用:" "$swap_free"
    fi

    echo ""
}

# ============================================================
# 日志分析功能
# ============================================================

# 分析系统日志
analyze_system_logs() {
    draw_header "系统日志分析"

    local lines="${1:-100}"
    # shellcheck disable=SC2034
    local log_type="${2:-all}" # 保留参数供未来扩展

    echo -e "  ${C_DIM}分析最近 $lines 条日志记录...${C_RESET}"
    echo ""

    # 分析 journalctl 日志
    if command -v journalctl &>/dev/null; then
        echo -e "  ${C_RESET}━━━ Journalctl 错误日志 ━━━${C_RESET}"
        journalctl -p err -n "$lines" --no-pager 2>/dev/null | tail -20 || msg_warn "无法读取 journalctl"
        echo ""
    fi

    # 分析 syslog
    if [[ -f /var/log/syslog ]]; then
        echo -e "  ${C_RESET}━━━ Syslog 错误记录 ━━━${C_RESET}"
        grep -i -E "(error|fail|critical|fatal)" /var/log/syslog 2>/dev/null | tail -20 || msg_warn "无法读取 syslog"
        echo ""
    fi

    # 分析 kern.log
    if [[ -f /var/log/kern.log ]]; then
        echo -e "  ${C_RESET}━━━ 内核日志错误 ━━━${C_RESET}"
        grep -i -E "(error|fail|critical|warn|hardware|mce)" /var/log/kern.log 2>/dev/null | tail -20 || msg_warn "无法读取 kern.log"
        echo ""
    fi

    # 分析 dmesg
    if command -v dmesg &>/dev/null; then
        echo -e "  ${C_RESET}━━━ 内核消息 (dmesg) ━━━${C_RESET}"
        dmesg -T 2>/dev/null | grep -i -E "(error|fail|warn|hardware|mce)" | tail -20 || msg_warn "无法读取 dmesg"
        echo ""
    fi

    # 显示日志统计
    echo -e "  ${C_RESET}━━━ 日志统计 ━━━${C_RESET}"
    local syslog_err kern_err journ_err

    if [[ -f /var/log/syslog ]]; then
        syslog_err=$(grep -c -i -E "(error|fail|critical|fatal)" /var/log/syslog 2>/dev/null || echo "0")
        draw_info_card "Syslog 错误数:" "$syslog_err"
    fi

    if [[ -f /var/log/kern.log ]]; then
        kern_err=$(grep -c -i -E "(error|fail|critical|warn)" /var/log/kern.log 2>/dev/null || echo "0")
        draw_info_card "内核日志错误数:" "$kern_err"
    fi

    if command -v journalctl &>/dev/null; then
        journ_err=$(journalctl -p err --no-pager 2>/dev/null | wc -l || echo "0")
        draw_info_card "Journalctl 错误数:" "$journ_err"
    fi

    echo ""
}

# 分析崩溃原因
analyze_crash_causes() {
    draw_header "崩溃原因分析"

    local found_issues=false

    # 1. 检查系统崩溃记录
    echo -e "  ${C_RESET}━━━ 系统崩溃记录 ━━━${C_RESET}"
    if [[ -f /var/crash ]]; then
        if [[ -d /var/crash ]] && [[ -n "$(find /var/crash -maxdepth 1 -mindepth 1 2>/dev/null)" ]]; then
            msg_warn "发现崩溃转储文件:"
            find /var/crash -maxdepth 1 -mindepth 1 -printf '%M %u %g %s %T+ %p\n' 2>/dev/null | tail -10
            found_issues=true
        else
            msg_ok "无崩溃转储文件"
        fi
    else
        msg_info "崩溃转储目录不存在"
    fi
    echo ""

    # 2. 检查内核恐慌记录
    echo -e "  ${C_RESET}━━━ 内核恐慌 (Kernel Panic) ━━━${C_RESET}"
    local panic_count
    if command -v journalctl &>/dev/null; then
        panic_count=$(journalctl -k --no-pager 2>/dev/null | grep -c -i "kernel panic" || echo "0")
        if [[ "$panic_count" -gt 0 ]]; then
            msg_warn "发现 $panic_count 次内核恐慌记录"
            journalctl -k --no-pager 2>/dev/null | grep -i "kernel panic" | tail -5
            found_issues=true
        else
            msg_ok "无内核恐慌记录"
        fi
    fi
    echo ""

    # 3. 检查硬件错误 (MCE - Machine Check Exception)
    echo -e "  ${C_RESET}━━━ 硬件错误 (MCE) ━━━${C_RESET}"
    local mce_count
    if [[ -f /var/log/mcelog ]]; then
        mce_count=$(wc -l </var/log/mcelog 2>/dev/null || echo "0")
        if [[ "$mce_count" -gt 0 ]]; then
            msg_warn "发现硬件错误记录:"
            tail -20 /var/log/mcelog
            found_issues=true
        else
            msg_ok "无 MCE 硬件错误"
        fi
    else
        # 检查 dmesg 中的 MCE
        if command -v dmesg &>/dev/null; then
            mce_count=$(dmesg 2>/dev/null | grep -c -i "mce\|hardware error" || echo "0")
            if [[ "$mce_count" -gt 0 ]]; then
                msg_warn "发现硬件错误记录:"
                dmesg 2>/dev/null | grep -i "mce\|hardware error" | tail -10
                found_issues=true
            else
                msg_ok "无硬件错误记录"
            fi
        fi
    fi
    echo ""

    # 4. 检查 OOM (Out of Memory) 杀手记录
    echo -e "  ${C_RESET}━━━ OOM 杀手记录 ━━━${C_RESET}"
    local oom_count
    if command -v journalctl &>/dev/null; then
        oom_count=$(journalctl --no-pager 2>/dev/null | grep -c "Out of memory\|oom-killer\|Killed process" || echo "0")
        if [[ "$oom_count" -gt 0 ]]; then
            msg_warn "发现 $oom_count 次 OOM 事件:"
            journalctl --no-pager 2>/dev/null | grep -E "Out of memory|oom-killer|Killed process" | tail -10
            found_issues=true
        else
            msg_ok "无 OOM 记录"
        fi
    fi
    echo ""

    # 5. 检查系统重启记录
    echo -e "  ${C_RESET}━━━ 系统重启记录 ━━━${C_RESET}"
    if command -v last &>/dev/null; then
        last -x reboot 2>/dev/null | head -10 || msg_warn "无法读取重启记录"
    fi
    echo ""

    # 6. 检查服务失败
    echo -e "  ${C_RESET}━━━ 失败的服务 ━━━${C_RESET}"
    if command -v systemctl &>/dev/null; then
        local failed_services
        failed_services=$(systemctl --failed --no-pager 2>/dev/null | grep -E "●|failed" | head -10)
        if [[ -n "$failed_services" ]]; then
            msg_warn "发现失败的服务:"
            echo "$failed_services"
            found_issues=true
        else
            msg_ok "无失败的服务"
        fi
    fi
    echo ""

    # 7. 检查磁盘错误
    echo -e "  ${C_RESET}━━━ 磁盘错误检查 ━━━${C_RESET}"
    if [[ -f /var/log/kern.log ]]; then
        local disk_err
        disk_err=$(grep -i -E "(I/O error|disk error|ata.*error|sda.*error)" /var/log/kern.log 2>/dev/null | tail -10)
        if [[ -n "$disk_err" ]]; then
            msg_warn "发现磁盘错误:"
            echo "$disk_err"
            found_issues=true
        else
            msg_ok "无磁盘错误记录"
        fi
    fi
    echo ""

    # 总结
    echo -e "  ${C_RESET}━━━ 分析总结 ━━━${C_RESET}"
    if $found_issues; then
        msg_warn "发现潜在问题，请检查上述日志"
    else
        msg_ok "未发现明显的系统崩溃问题"
    fi

    echo ""
}

# ============================================================
# 资源监控
# ============================================================

# 配置 systemd-oomd 防护
configure_oom_protection() {
    draw_header "OOM 防护配置"

    if ! systemctl list-unit-files systemd-oomd.service &>/dev/null; then
        msg_err "systemd-oomd 未安装或不可用"
        return 1
    fi

    msg_info "将启用 systemd-oomd 并写入推荐配置"
    msg_info "默认内存压力阈值: 60% / 30s"
    msg_info "Swap 使用阈值: 90%"

    if ! confirm_action "是否继续配置？"; then
        msg_info "操作已取消"
        return 0
    fi

    local conf_dir="/etc/systemd/oomd.conf.d"
    local conf_file="${conf_dir}/90-user-manager.conf"
    local dropin_dir="/etc/systemd/system/systemd-oomd.service.d"
    local dropin_file="${dropin_dir}/90-user-manager.conf"

    priv_mkdir -p "$conf_dir" || return 1
    priv_mkdir -p "$dropin_dir" || return 1

    if ! write_privileged_text_file "$conf_file" "0644" "root:root" <<'EOF'; then
[OOM]
DefaultMemoryPressureLimit=60%
DefaultMemoryPressureDurationSec=30s
SwapUsedLimit=90%
EOF
        return 1
    fi

    if ! write_privileged_text_file "$dropin_file" "0644" "root:root" <<'EOF'; then
[Service]
OOMScoreAdjust=-900
EOF
        return 1
    fi

    priv_systemctl daemon-reload || return 1
    priv_systemctl enable --now systemd-oomd.service || return 1
    priv_systemctl restart systemd-oomd.service || return 1

    msg_ok "systemd-oomd 已启用并生效"
    msg_info "配置文件: ${conf_file}"
    msg_info "服务保护: ${dropin_file}"
    echo ""
}

# 启动 htop 资源监控
launch_htop_monitor() {
    draw_header "htop 资源监控"

    if ! command -v htop &>/dev/null; then
        msg_warn "未检测到 htop"
        if confirm_action "是否安装 htop？" "Y"; then
            priv_apt_get update || return 1
            priv_apt_get install -y htop || return 1
            msg_ok "htop 安装完成"
        else
            msg_info "已取消安装"
            return 0
        fi
    fi

    msg_info "退出 htop 后将返回菜单"
    htop
    echo ""
}

# 启动 btop 资源监控
launch_btop_monitor() {
    draw_header "btop 资源监控"

    if ! command -v btop &>/dev/null; then
        msg_warn "未检测到 btop"
        if confirm_action "是否安装 btop？" "Y"; then
            priv_apt_get update || return 1
            priv_apt_get install -y btop || return 1
            msg_ok "btop 安装完成"
        else
            msg_info "已取消安装"
            return 0
        fi
    fi

    msg_info "退出 btop 后将返回菜单 (按 q 退出)"
    echo ""

    # btop 可能需要终端重置
    btop

    # 清理终端
    clear
    echo ""
}

# ============================================================
# 硬件健康检查
# ============================================================

# 检查硬件健康状态
# ============================================================
# check_hardware_health - 硬件健康检查
# ============================================================
# 无参数函数，检查 CPU 温度、风扇、电池、磁盘 SMART、内存错误
# Returns: 0 始终成功
# ============================================================
check_hardware_health() {
    # 防御性检查：确保核心 UI 函数可用
    if ! declare -F draw_header &>/dev/null; then
        echo "错误: draw_header 函数不可用" >&2
        return 1
    fi

    draw_header "硬件健康检查"

    local issues=0

    # CPU 温度检查
    echo -e "  ${C_RESET}━━━ CPU 温度 ━━━${C_RESET}"
    if command -v sensors &>/dev/null; then
        sensors 2>/dev/null | grep -E "(Core|Package|temp|°C)" | head -10 || msg_info "无法读取传感器数据"
    else
        msg_warn "lm-sensors 未安装"
        if [[ -d /sys/class/thermal ]]; then
            for zone in /sys/class/thermal/thermal_zone*; do
                if [[ -f "$zone/temp" ]]; then
                    local temp type
                    temp=$(cat "$zone/temp" 2>/dev/null)
                    type=$(cat "$zone/type" 2>/dev/null || echo "Unknown")
                    if [[ "$temp" =~ ^[0-9]+$ ]]; then
                        local temp_c=$((temp / 1000))
                        draw_info_card "$type:" "${temp_c}°C"
                    fi
                fi
            done
        fi
    fi
    echo ""

    # 风扇状态
    echo -e "  ${C_RESET}━━━ 风扇状态 ━━━${C_RESET}"
    if command -v sensors &>/dev/null; then
        sensors 2>/dev/null | grep -i fan | head -5 || msg_info "无风扇信息"
    else
        msg_info "需要 lm-sensors 读取风扇状态"
    fi
    echo ""

    # 电池状态 (笔记本)
    echo -e "  ${C_RESET}━━━ 电池状态 ━━━${C_RESET}"
    if [[ -d /sys/class/power_supply ]]; then
        for bat in /sys/class/power_supply/BAT*; do
            if [[ -d "$bat" ]]; then
                local capacity status
                capacity=$(cat "$bat/capacity" 2>/dev/null || echo "N/A")
                status=$(cat "$bat/status" 2>/dev/null || echo "N/A")
                draw_info_card "电池:" "$capacity% ($status)"
            fi
        done
    else
        msg_info "无电池检测"
    fi
    echo ""

    # 磁盘健康 (SMART)
    echo -e "  ${C_RESET}━━━ 磁盘健康 (SMART) ━━━${C_RESET}"
    if command -v smartctl &>/dev/null; then
        local disks
        disks=$(lsblk -d -o NAME 2>/dev/null | grep -E "^sd|^nvme|^vd" | head -5)
        for disk in $disks; do
            local smart_status
            smart_status=$(priv_smartctl -H "/dev/$disk" 2>/dev/null | grep -E "SMART|PASSED|FAILED" | head -1)
            if [[ -n "$smart_status" ]]; then
                draw_info_card "/dev/$disk:" "$smart_status"
            fi
        done
    else
        msg_info "smartmontools 未安装，跳过 SMART 检查"
    fi
    echo ""

    # 内存错误检查
    echo -e "  ${C_RESET}━━━ 内存错误 ━━━${C_RESET}"
    if [[ -f /sys/devices/system/edac/mc/mc0/ce_count ]]; then
        local ce_count ue_count
        ce_count=$(cat /sys/devices/system/edac/mc/mc0/ce_count 2>/dev/null || echo "0")
        ue_count=$(cat /sys/devices/system/edac/mc/mc0/ue_count 2>/dev/null || echo "0")
        draw_info_card "可纠正错误 (CE):" "$ce_count"
        draw_info_card "不可纠正错误 (UE):" "$ue_count"
        if [[ "$ue_count" -gt 0 ]]; then
            msg_err "发现内存硬件错误！"
            ((issues++))
        fi
    else
        msg_info "无 EDAC 内存错误计数"
    fi
    echo ""

    # 总结
    echo -e "  ${C_RESET}━━━ 检查总结 ━━━${C_RESET}"
    if [[ $issues -gt 0 ]]; then
        msg_warn "发现 $issues 个硬件问题，请检查详细日志"
    else
        msg_ok "硬件健康状态正常"
    fi

    echo ""
}
# ============================================================
# 硬件检测功能
# ============================================================

# 显示 CPU 详细信息
show_cpu_info() {
    draw_header "CPU 详细信息"

    if [[ -f /proc/cpuinfo ]]; then
        local cpu_model cpu_cores
        cpu_model=$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | xargs)
        cpu_cores=$(grep -c "^processor" /proc/cpuinfo)

        draw_info_card "型号:" "$cpu_model" "$C_BOLD"
        draw_info_card "核心数:" "$cpu_cores" "$C_RESET"

        # 获取 CPU 频率
        if [[ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ]]; then
            local freq_mhz
            freq_mhz=$(awk '{printf "%.0f", $1/1000}' /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null)
            draw_info_card "当前频率:" "${freq_mhz} MHz" "$C_RESET"
        fi

        # 获取负载
        local load1 load5 load15
        IFS=' ' read -r load1 load5 load15 _ </proc/loadavg
        draw_info_card "系统负载:" "1min:${load1} 5min:${load5} 15min:${load15}" "$C_RESET"

        echo ""
        msg_info "详细 CPU 信息（/proc/cpuinfo）:"
        echo "${C_DIM}"
        grep -E "(processor|vendor_id|cpu family|model|model name|stepping|microcode|cpu MHz|cache size)" /proc/cpuinfo | head -40 | sed 's/^/  /'
        echo "${C_RESET}"
    else
        msg_err "无法读取 /proc/cpuinfo"
        return 1
    fi
}

# 显示内存详细信息（使用 dmidecode 和 /proc/meminfo）
show_memory_info_detailed() {
    draw_header "内存详细信息"

    # 从 /proc/meminfo 获取信息
    if [[ -f /proc/meminfo ]]; then
        local total_mem free_mem available_mem buffers cached
        total_mem=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
        free_mem=$(awk '/^MemFree:/ {print $2}' /proc/meminfo)
        available_mem=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
        buffers=$(awk '/^Buffers:/ {print $2}' /proc/meminfo)
        cached=$(awk '/^Cached:/ {print $2}' /proc/meminfo)

        # 转换为 GB
        local total_gb free_gb avail_gb
        total_gb=$(awk "BEGIN {printf \"%.2f\", $total_mem/1024/1024}")
        free_gb=$(awk "BEGIN {printf \"%.2f\", $free_mem/1024/1024}")
        avail_gb=$(awk "BEGIN {printf \"%.2f\", $available_mem/1024/1024}")

        draw_info_card "总内存:" "${total_gb} GB" "$C_BOLD"
        draw_info_card "可用内存:" "${avail_gb} GB" "$C_BGREEN"
        draw_info_card "空闲内存:" "${free_gb} GB" "$C_RESET"
        draw_info_card "Buffers:" "$(awk "BEGIN {printf \"%.2f\", $buffers/1024/1024}") GB" "$C_DIM"
        draw_info_card "Cached:" "$(awk "BEGIN {printf \"%.2f\", $cached/1024/1024}") GB" "$C_DIM"

        # 计算使用率
        local used_pct
        used_pct=$(awk "BEGIN {printf \"%.0f\", 100 * ($total_mem - $available_mem) / $total_mem}")
        printf '  %s ' "${C_BOLD}内存使用率:${C_RESET}"
        draw_usage_bar "$used_pct" 30
        echo ""

        echo ""
    fi

    # 使用 dmidecode 获取物理内存信息
    if command -v dmidecode &>/dev/null; then
        msg_step "正在获取物理内存信息 (dmidecode)..."

        local mem_info
        mem_info=$(priv_exec dmidecode -t memory 2>/dev/null | grep -E "(Locator:|Size:|Speed:|Manufacturer:|Type:|Part Number:|Configured)" | head -60 || echo "")

        if [[ -n "$mem_info" ]]; then
            echo ""
            msg_info "物理内存模块信息:"
            echo "${C_DIM}"
            sed 's/^/  /' <<<"$mem_info"
            echo "${C_RESET}"
        fi
    else
        msg_warn "未安装 dmidecode，无法获取物理内存信息"
    fi

    # 显示 Swap 信息
    echo ""
    msg_info "Swap 信息:"
    if [[ -f /proc/swaps ]]; then
        echo "${C_DIM}"
        sed 's/^/  /' /proc/swaps
        echo "${C_RESET}"
    fi
}

# 显示磁盘信息
show_disk_info() {
    draw_header "磁盘信息"

    # 显示磁盘分区信息
    msg_info "磁盘分区信息:"
    echo "${C_DIM}"
    lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,MODEL | sed 's/^/  /'
    echo "${C_RESET}"

    echo ""

    # 显示文件系统使用情况
    msg_info "文件系统使用情况:"
    echo "${C_DIM}"
    df -h -x tmpfs -x devtmpfs | sed 's/^/  /'
    echo "${C_RESET}"

    echo ""

    # 显示磁盘 I/O 统计
    msg_info "磁盘 I/O 统计 (iostat):"
    if command -v iostat &>/dev/null; then
        echo "${C_DIM}"
        iostat -x 1 1 | tail -n +4 | sed 's/^/  /'
        echo "${C_RESET}"
    else
        msg_warn "未安装 iostat，无法显示磁盘 I/O 统计"
    fi
}

# 显示网络硬件信息
show_network_hardware_info() {
    draw_header "网络硬件信息"

    msg_info "网络接口信息:"
    echo "${C_DIM}"
    ip -s link show | sed 's/^/  /'
    echo "${C_RESET}"

    echo ""

    # 显示 PCI 网络设备
    if command -v lspci &>/dev/null; then
        msg_info "PCI 网络设备:"
        echo "${C_DIM}"
        lspci | grep -i net | sed 's/^/  /'
        echo "${C_RESET}"
    fi

    echo ""

    # 显示网络统计
    msg_info "网络连接统计:"
    echo "${C_DIM}"
    ss -s | sed 's/^/  /'
    echo "${C_RESET}"
}

# 运行完整的硬件检测
run_full_hardware_check() {
    draw_header "完整硬件检测"

    msg_info "开始完整硬件检测..."
    echo ""

    show_cpu_info
    pause_continue

    show_memory_info_detailed
    pause_continue

    show_disk_info
    pause_continue

    show_network_hardware_info
    pause_continue

    msg_ok "完整硬件检测完成！"
}

# ============================================================
# Cron 辅助函数（从 common.sh 迁移）
# ============================================================

read_root_crontab() (
    umask 077
    local tmp rc=0
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    if declare -F priv_crontab >/dev/null 2>&1; then
        LC_ALL=C priv_crontab -l >"$tmp/table" 2>"$tmp/error" || rc=$?
    else
        LC_ALL=C run_privileged crontab -l >"$tmp/table" 2>"$tmp/error" || rc=$?
    fi
    if ((rc == 0)); then
        cat "$tmp/table"
    elif ((rc == 1)) && [[ ! -s "$tmp/table" && "$(cat "$tmp/error")" == "no crontab for root" ]]; then
        return 0
    else
        printf '无法读取管理员定时任务，未按空列表处理。\n' >&2
        return 1
    fi
)

install_root_crontab() {
    if declare -F priv_crontab >/dev/null 2>&1; then
        priv_crontab -
    else
        run_privileged crontab -
    fi
}

# Read the complete table before preparing a replacement. Never install a partial read.
# Only the project's own entries (whose command is the exact script) are touched.
_edit_managed_root_crontab() (
    umask 077
    local mode="$1" script="$2" value="${3:-}" tmp row
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    read_root_crontab >"$tmp/old" || return 1
    {
        while IFS= read -r row || [[ -n "$row" ]]; do
            if [[ "$mode" != append && "$row" =~ ^[[:space:]]*[^#[:space:]]+([[:space:]]+[^[:space:]]+){4}[[:space:]]+([^[:space:]]+)[[:space:]]*$ && "${BASH_REMATCH[2]}" == "$script" ]]; then
                if [[ "$mode" == move ]]; then
                    printf '%s\n' "${row/"$script"/"$value"}" || return 1
                fi
                continue
            fi
            printf '%s\n' "$row" || return 1
        done <"$tmp/old"
        if [[ "$mode" == set || "$mode" == append ]]; then
            printf '%s\n' "$value" || return 1
        fi
    } >"$tmp/new" || return 1
    cmp -s "$tmp/old" "$tmp/new" && return 0
    install_root_crontab <"$tmp/new"
)

rewrite_root_crontab_without_literal() { _edit_managed_root_crontab remove "$1"; }
set_root_crontab_script_line() { _edit_managed_root_crontab set "$1" "$2"; }
move_root_crontab_script() { _edit_managed_root_crontab move "$1" "$2"; }
append_root_crontab_line() { _edit_managed_root_crontab append "" "$1"; }

find_root_crontab_line() {
    local literal="$1"
    read_root_crontab | grep -F -- "$literal" || true
}
