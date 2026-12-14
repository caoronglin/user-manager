#!/bin/bash
# rl-ops-center.sh - 统一运维扩展中心（合并原 rl-report.sh / rl-gpu.sh / 定时任务 / 备份策略 / 网络防火墙 / 高危审计 / 多主机）
set -Eeuo pipefail
IFS=$'\n\t'

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"
# shellcheck source=lib/cli_common.sh
source "$rl_project_root/lib/cli_common.sh"
rl_cli_install_err_trap

rl_usage() {
    cat <<'EOF'
用法: rl-ops-center.sh <子命令> [参数]

运维报告（TUI 原生纯文本 / Markdown，不生成独立 HTML）:
  report-summary                  综合运维巡检报告
  report-quota                    磁盘挂载与用户配额报告
  report-resource                 systemd cgroup v2 资源限制与实时使用报告
  report-jobs                     作业与计算负载统计（进程/线程/CSV/Slurm）
  report-high-risk                高危敏感操作审计汇总
  report-audit                    审计日志摘要、操作趋势与异常分析
  report-export [路径]            导出纯文本 Markdown 报告（拒绝 .html）

GPU 管理与预设调度:
  gpu-status                      GPU 硬件状态、活跃进程与已配置调度策略
  gpu-presets                     列出预设策略 (shared/single-gpu/multi-gpu/cpu-only)
  gpu-get <用户名>                查询指定用户 GPU 策略
  gpu-apply <用户> <策略> [卡号]  为用户应用预设 GPU 调度策略

定时任务 / 备份策略 / 网络 / 高危审计 / 多主机:
  timers-list                     查看受管 systemd 定时任务及可用模板
  timers-install <profile>        安装并启用定时任务 (weekly-report|account-health-check|backup-nightly|quota-audit)
  timers-remove <unit>            卸载指定定时任务
  backup-policy                   查看备份保留与压缩策略、定时备份计划
  backup-cleanup [用户] [保留份数] 按保留策略清理过期备份 (默认保留 5 份)
  network-summary                 查看网络接口、Netplan 配置与防火墙状态摘要
  high-risk-audit [条数]          查看高危敏感操作审计记录 (默认最近 50 条)
  hosts-summary                   查看多主机清单与状态摘要
  -h, --help                      显示此帮助
EOF
}

case "${1:-}" in
-h | --help | "")
    rl_usage
    exit 0
    ;;
esac

rl_cli_bootstrap "$rl_project_root" full 0

render_host_section() {
    local host kernel uptime_str load_str mem_str net_str
    host="$(hostname 2>/dev/null || echo unknown)"
    kernel="$(uname -sr 2>/dev/null || echo unknown)"
    uptime_str="$(uptime -p 2>/dev/null || uptime 2>/dev/null || echo unknown)"
    load_str="$(awk '{printf "%s %s %s", $1, $2, $3}' /proc/loadavg 2>/dev/null || echo N/A)"
    mem_str="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {printf "已用 %s / 总计 %s (可用 %s)", $3, $2, $7}' || true)"
    if [[ -z "$mem_str" ]] && [[ -r /proc/meminfo ]]; then
        mem_str="$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t>0) printf "已用 %.1f GiB / 总计 %.1f GiB (可用 %.1f GiB)", (t-a)/1048576, t/1048576, a/1048576; else print "N/A"}' /proc/meminfo)"
    fi
    [[ -n "$mem_str" ]] || mem_str="N/A"
    net_str="$(report_get_system_network_usage 2>/dev/null || echo 不可用)"

    cat <<EOF
# 运维巡检报告
生成时间: $(date '+%Y-%m-%d %H:%M:%S')
主机名称: ${host}
内核版本: ${kernel}
运行时间: ${uptime_str}
系统负载: ${load_str}
内存概况: ${mem_str}
网络累计: ${net_str}
EOF
}

render_quota_section() {
    echo ""
    echo "## 磁盘与配额报告"
    if declare -F show_disk_overview >/dev/null 2>&1; then
        show_disk_overview 2>/dev/null | rl_cli_strip_ansi || echo "(暂无已挂载数据盘概览)"
    fi
    echo ""
    if declare -F generate_quota_report >/dev/null 2>&1; then
        generate_quota_report 2>/dev/null | rl_cli_strip_ansi || echo "(配额报告暂不可读)"
    else
        echo "(配额模块未加载)"
    fi
}

render_resource_section() {
    echo ""
    echo "## systemd cgroup v2 资源限制与使用"
    if declare -F generate_resource_report >/dev/null 2>&1; then
        generate_resource_report 2>/dev/null | rl_cli_strip_ansi || echo "(资源配置报告暂不可读)"
    fi
    echo ""
    if declare -F show_user_resource_usage >/dev/null 2>&1; then
        show_user_resource_usage 2>/dev/null | rl_cli_strip_ansi || echo "(实时资源使用暂不可读)"
    fi
}

render_security_section() {
    echo ""
    echo "## 安全基线与 SSH 防护态势"
    if declare -F security_baseline_summarize_sshd >/dev/null 2>&1; then
        security_baseline_summarize_sshd 2>/dev/null | rl_cli_strip_ansi || echo "(sshd 基线暂不可读)"
    fi
    echo ""
    if [[ -x "$rl_project_root/scripts/rl-ssh-guard.sh" ]]; then
        bash "$rl_project_root/scripts/rl-ssh-guard.sh" status 2>/dev/null | rl_cli_strip_ansi || true
    fi
}

render_jobs_section() {
    echo ""
    echo "## 作业与计算负载统计"
    echo ""
    echo "### 活跃用户进程与资源排行 (Top 15)"
    printf '%-14s %6s %7s %7s %7s\n' "USER" "PROCS" "THREADS" "CPU%" "MEM%"
    ps -eo user:20,nlwp,pcpu,pmem --no-headers 2>/dev/null | awk '
        { procs[$1]++; thr[$1]+=$2; cpu[$1]+=$3; mem[$1]+=$4 }
        END {
            for (u in procs) {
                printf "%-14s %6d %7d %6.1f%% %6.1f%%\n", u, procs[u], thr[u], cpu[u], mem[u]
            }
        }' | sort -k4 -rn | awk 'NR <= 15' || true

    echo ""
    echo "### 历史作业提交统计 (近 30 天 · JOB_STATS_DIR / Slurm)"
    local stats_dir="${JOB_STATS_DIR:-${DATA_BASE:-/tmp}/job_stats}"
    local found_csv=0 f base_u cnt
    if [[ -d "$stats_dir" ]]; then
        for f in "$stats_dir"/*.csv; do
            [[ -f "$f" && "$f" != *_traffic.csv ]] || continue
            found_csv=1
            base_u="$(basename "$f" .csv)"
            cnt="$(report_count_user_job_submissions "$base_u" 30 2>/dev/null || echo 0)"
            printf '  %-16s 近30天作业提交: %s 次\n' "$base_u" "$cnt"
        done
    fi
    ((found_csv == 0)) && echo "  (暂无本地 CSV 作业统计记录，目录: $stats_dir)"

    if command -v squeue >/dev/null 2>&1; then
        echo ""
        echo "### Slurm 实时队列 (squeue)"
        report_run_timeout 5 squeue -o "%.10i %.12u %.12j %.8T %.10M %.4D %R" 2>/dev/null | awk 'NR <= 20' || echo "  (squeue 查询超时或无权限)"
    fi
}

render_high_risk_section() {
    echo ""
    echo "## 高危敏感操作审计摘要"
    if declare -F audit_query_high_risk >/dev/null 2>&1; then
        audit_query_high_risk 30
    else
        echo "(高危审计模块未加载)"
    fi
}

render_audit_section() {
    echo ""
    echo "## 审计日志与异常分析"
    if declare -F generate_log_summary >/dev/null 2>&1; then
        generate_log_summary 2>/dev/null | rl_cli_strip_ansi || echo "(暂无审计摘要)"
    fi
    echo ""
    if declare -F analyze_operation_trends >/dev/null 2>&1; then
        analyze_operation_trends 2>/dev/null | rl_cli_strip_ansi || true
    fi
    echo ""
    if declare -F analyze_anomalies >/dev/null 2>&1; then
        analyze_anomalies 2>/dev/null | rl_cli_strip_ansi || true
    fi
}

render_summary_report() {
    render_host_section
    echo ""
    echo "## 用户统计概览"
    if declare -F generate_user_statistics >/dev/null 2>&1; then
        generate_user_statistics 2>/dev/null | rl_cli_strip_ansi || echo "(用户统计暂不可用)"
    fi
    render_quota_section
    render_resource_section
    render_security_section
    render_jobs_section
    render_high_risk_section
    render_audit_section
}

export_markdown_report() {
    local target="${1:-}"
    local default_dir="${REPORT_DIR:-/tmp/user-manager-reports}"
    if [[ -z "$target" ]]; then
        mkdir -p "$default_dir" && chmod 700 "$default_dir"
        target="${default_dir}/ops_report_$(date '+%Y%m%d_%H%M%S').md"
    else
        rl_cli_validate_markdown_export_path "$target" || return 1
        mkdir -p "$(dirname "$target")"
    fi

    local tmp_file
    tmp_file="$(mktemp "${target}.tmp.XXXXXX")"
    chmod 600 "$tmp_file"
    if render_summary_report >"$tmp_file"; then
        mv -f "$tmp_file" "$target"
        echo "已导出纯文本 Markdown 运维报告: $target"
    else
        rm -f "$tmp_file"
        echo "错误: 生成运维报告失败" >&2
        return 1
    fi
}

cmd="${1:-}"
shift || true

case "$cmd" in
report-summary)
    render_summary_report
    ;;
report-quota)
    render_host_section
    render_quota_section
    ;;
report-resource)
    render_host_section
    render_resource_section
    ;;
report-jobs)
    render_host_section
    render_jobs_section
    ;;
report-high-risk)
    render_host_section
    render_high_risk_section
    ;;
report-audit)
    render_host_section
    render_audit_section
    ;;
report-export)
    export_markdown_report "${1:-}" || exit $?
    ;;
gpu-status)
    echo "=== GPU 设备与运行状态 ==="
    show_gpu_status 2>/dev/null || true
    echo ""
    echo "=== GPU 活跃进程 ==="
    show_gpu_processes 2>/dev/null || true
    echo ""
    echo "=== 预设 GPU 调度策略目录 ==="
    gpu_list_presets
    echo ""
    echo "=== 已分配的用户 GPU 策略 ==="
    gpu_list_user_policies
    ;;
gpu-presets)
    gpu_list_presets
    ;;
gpu-get)
    gpu_get_user_policy "${1:-}" || exit $?
    ;;
gpu-apply)
    gpu_apply_user_preset "${1:-}" "${2:-}" "${3:-}" || exit $?
    ;;
timers-list)
    echo "=== 可用定时任务模板 (systemd timer profiles) ==="
    printf '%-22s %-18s %-10s %s\n' "PROFILE" "ON_CALENDAR" "DELAY" "说明"
    printf '%-22s %-18s %-10s %s\n' "weekly-report" "weekly" "30m" "每周运维巡检与汇总"
    printf '%-22s %-18s %-10s %s\n' "account-health-check" "daily" "15m" "每日账号与配额健康体检"
    printf '%-22s %-18s %-10s %s\n' "backup-nightly" "*-*-* 02:30:00" "20m" "每日凌晨全量备份与 SHA256 校验"
    printf '%-22s %-18s %-10s %s\n' "quota-audit" "*-*-* 06:00:00" "10m" "每日配额与审计摘要巡检"
    echo ""
    echo "=== 当前系统已注册 Timers ==="
    if command -v systemctl >/dev/null 2>&1; then
        systemd_timer_list_timers 2>/dev/null | awk 'NR <= 40' || echo "(systemd 未运行或无权限读取)"
    else
        echo "(未检测到 systemctl)"
    fi
    ;;
timers-install)
    profile="${1:-}"
    systemd_timer_install_profile "$profile"
    if declare -F audit_record_high_risk >/dev/null 2>&1; then
        audit_record_high_risk "timer.install" "$profile" "systemd timer profile installed" || true
    fi
    ;;
timers-remove)
    unit="${1:-}"
    systemd_timer_remove "$unit"
    if declare -F audit_record_high_risk >/dev/null 2>&1; then
        audit_record_high_risk "timer.remove" "$unit" "systemd timer removed" || true
    fi
    ;;
backup-policy)
    echo "=== 备份策略与压缩配置 ==="
    printf '备份根目录:     %s\n' "${BACKUP_BASE:-/var/backups/user-manager}"
    printf '默认压缩格式:   %s (支持: zstd / squashfs / cram)\n' "${BACKUP_FORMAT:-zstd}"
    printf 'Zstd 压缩级别:  %s (安全范围: 1-19)\n' "${BACKUP_COMPRESS_LEVEL:-3}"
    printf '保留份数上限:   %s 份/用户\n' "${BACKUP_MAX_KEEP:-5}"
    printf '保留天数上限:   %s 天\n' "${BACKUP_RETENTION_DAYS:-30}"
    printf 'SHA256 校验:    已启用 (归档后自动写入 .sha256)\n'
    echo ""
    echo "=== 已配置的定时备份计划 ==="
    if declare -F show_backup_schedules >/dev/null 2>&1; then
        show_backup_schedules 2>/dev/null || echo "(暂无定时备份计划)"
    fi
    ;;
backup-cleanup)
    target_user="${1:-}"
    keep_count="${2:-${BACKUP_MAX_KEEP:-5}}"
    if [[ ! "$keep_count" =~ ^[0-9]+$ ]] || ((keep_count < 1 || keep_count > 365)); then
        echo "错误: 保留份数必须为 1-365 的正整数" >&2
        exit 1
    fi
    if [[ -n "$target_user" ]] && ! rl_cli_valid_username "$target_user"; then
        echo "错误: 非法用户名: $target_user" >&2
        exit 1
    fi
    base_dir="${BACKUP_BASE:-/var/backups/user-manager}"
    if [[ ! -d "$base_dir" ]]; then
        echo "备份目录不存在，无需清理: $base_dir"
        exit 0
    fi
    removed=0
    _cleanup_one_dir() {
        local u_dir="$1" i
        [[ -d "$u_dir" && ! -L "$u_dir" ]] || return 0
        mapfile -t archives < <(find "$u_dir" -maxdepth 1 -type f \( -name '*.tar.zst' -o -name '*.sqsh' -o -name '*.tar.gz' \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | awk '{$1=""; sub(/^ /,""); print}')
        if ((${#archives[@]} > keep_count)); then
            for ((i = keep_count; i < ${#archives[@]}; i++)); do
                rm -f -- "${archives[$i]}" "${archives[$i]}.sha256"
                ((removed += 1))
            done
        fi
    }
    if [[ -n "$target_user" ]]; then
        _cleanup_one_dir "$base_dir/$target_user"
    else
        for u_dir in "$base_dir"/*; do
            _cleanup_one_dir "$u_dir"
        done
    fi
    if declare -F audit_record_high_risk >/dev/null 2>&1 && ((removed > 0)); then
        audit_record_high_risk "backup.purge" "${target_user:-all}" "keep=${keep_count} removed=${removed}" || true
    fi
    printf '备份保留策略清理完成: 保留最近 %s 份，共清理 %s 个过期归档\n' "$keep_count" "$removed"
    ;;
network-summary)
    echo "=== 网络接口与路由摘要 ==="
    if command -v ip >/dev/null 2>&1; then
        ip -br addr 2>/dev/null || true
    else
        echo "(未检测到 ip 命令)"
    fi
    echo ""
    echo "=== Netplan 配置摘要 ==="
    if declare -F network_stack_summarize_netplan_configs >/dev/null 2>&1; then
        network_stack_summarize_netplan_configs 2>/dev/null || echo "(无 Netplan 配置)"
    fi
    echo ""
    echo "=== 防火墙状态 (UFW / nftables) ==="
    if command -v ufw >/dev/null 2>&1; then
        ufw status 2>/dev/null || echo "(需要 root 权限查看 UFW 状态)"
    elif command -v nft >/dev/null 2>&1; then
        nft list tables 2>/dev/null || echo "(需要 root 权限查看 nftables)"
    else
        echo "(未检测到 ufw/nft)"
    fi
    ;;
high-risk-audit)
    limit="${1:-50}"
    if declare -F audit_query_high_risk >/dev/null 2>&1; then
        audit_query_high_risk "$limit"
    else
        echo "(高危审计模块未加载)"
    fi
    ;;
hosts-summary)
    if [[ -x "$rl_project_root/scripts/rl-hosts.sh" ]]; then
        bash "$rl_project_root/scripts/rl-hosts.sh" list 2>/dev/null || echo "(暂无多主机清单配置)"
    else
        echo "(未找到 rl-hosts.sh)"
    fi
    ;;
*)
    echo "错误: 未知子命令: $cmd" >&2
    rl_usage >&2
    exit 2
    ;;
esac
