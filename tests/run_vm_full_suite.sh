#!/bin/bash
# run_vm_full_suite.sh - 虚拟机真机全方位验证套件（安全 / 权限 / 冒烟 / 消融）
set -uo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_ROOT" || exit 1

PASS=0
FAIL=0

check_case() {
    local category="$1" name="$2"
    shift 2
    if "$@"; then
        printf '  [PASS] [%s] %s\n' "$category" "$name"
        PASS=$((PASS + 1))
    else
        printf '  [FAIL] [%s] %s\n' "$category" "$name"
        FAIL=$((FAIL + 1))
    fi
}

TMP_WORK="$(mktemp -d)"
trap 'rm -rf "$TMP_WORK"' EXIT

echo "============================================================"
echo "  User-Manager VM 全方位测试套件 (Security/Perm/Smoke/Ablation)"
echo "============================================================"

# ------------------------------------------------------------
# 1. 安全测试 (Security)
# ------------------------------------------------------------
echo ""
echo ">>> [1/4] 安全测试 (Security)"

sec_timer_injection() {
    (
        source lib/systemd_timer_core.sh
        local bad
        bad="$(printf 'bad\nExecStart=/bin/sh')"
        ! _systemd_timer_normalize_base_name "../etc/passwd" >/dev/null 2>&1 &&
            ! systemd_timer_generate_service_unit "ok" "$bad" "/bin/true" >/dev/null 2>&1
    )
}
check_case "SECURITY" "systemd timer 拦截路径穿越与换行注入" sec_timer_injection

sec_gpu_symlink_and_injection() {
    local pdir="$TMP_WORK/gpu_sec"
    mkdir -p "$pdir"
    ln -sf /tmp/should_not_touch "$pdir/symuser.env"
    GPU_POLICY_DIR="$pdir" bash -c '
        source lib/gpu_core.sh
        ! gpu_apply_user_preset "bad;user" "shared" >/dev/null 2>&1 &&
        ! gpu_apply_user_preset "alice" "evil-preset" >/dev/null 2>&1 &&
        ! gpu_apply_user_preset "alice" "single-gpu" "0;id" >/dev/null 2>&1 &&
        ! gpu_apply_user_preset "symuser" "shared" >/dev/null 2>&1
    '
}
check_case "SECURITY" "GPU 调度拦截参数注入与符号链接写入攻击" sec_gpu_symlink_and_injection

sec_high_risk_audit_hardening() {
    local adir="$TMP_WORK/audit_sec"
    mkdir -m 700 -p "$adir"
    (
        export HIGH_RISK_AUDIT_DIR="$adir"
        export HIGH_RISK_NOTIFY_DISABLED=1
        source lib/audit_core.sh
        local forged
        forged="$(printf 'line1\nFAKE_LOG')"
        audit_record_high_risk "user.delete" "alice" "$forged" "tester"
        local f="$HIGH_RISK_AUDIT_DIR/high_risk_audit.log"
        [[ -f "$f" ]] &&
            [[ "$(stat -c %a "$f")" == "600" ]] &&
            [[ "$(wc -l <"$f")" == "1" ]] &&
            grep -q '"severity":"HIGH_RISK"' "$f" && ! grep -q "FAKE_LOG" "$f"
    )
}
check_case "SECURITY" "高危审计日志防 CRLF 伪造且强制 600 权限" sec_high_risk_audit_hardening

sec_report_rejects_html_and_traversal() {
    ! bash scripts/rl-ops-center.sh report-export "$TMP_WORK/out.html" >/dev/null 2>&1 &&
        ! bash scripts/rl-ops-center.sh report-export "$TMP_WORK/../escape.md" >/dev/null 2>&1
}
check_case "SECURITY" "运维报告拒绝导出独立 HTML 与路径穿越" sec_report_rejects_html_and_traversal

# ------------------------------------------------------------
# 2. 权限测试 (Permission)
# ------------------------------------------------------------
echo ""
echo ">>> [2/4] 权限测试 (Permission)"

perm_entry_scripts_executable() {
    local f
    for f in scripts/rl-*.sh run.sh user_manager.sh tui_manager.sh; do
        [[ -x "$f" ]] || return 1
    done
    return 0
}
check_case "PERM" "全部入口脚本均具备可执行权限 (+x)" perm_entry_scripts_executable

perm_export_file_mode_600() {
    local md="$TMP_WORK/report_perm.md"
    bash scripts/rl-ops-center.sh report-export "$md" >/dev/null 2>&1 &&
        [[ "$(stat -c %a "$md")" == "600" ]]
}
check_case "PERM" "导出的 Markdown 运维报告默认 600 权限" perm_export_file_mode_600

perm_dual_quota_foreign_owner_detect() {
    local hdir="$TMP_WORK/fake_home"
    mkdir -p "$hdir"
    dd if=/dev/zero of="$hdir/sample.bin" bs=1024 count=32 2>/dev/null
    local cur_user
    cur_user="$(id -un)"
    local out
    out="$(bash -c "
        source lib/bootstrap.sh
        um_load_profile full
        get_user_dual_usage '$cur_user' '$hdir' '/'
    " 2>/dev/null || true)"
    # 格式: quota_used:quota_limit:actual_bytes:foreign_bytes:home:mp
    local actual
    actual="$(echo "$out" | cut -d: -f3)"
    [[ "$actual" =~ ^[0-9]+$ ]] && ((actual >= 32768))
}
check_case "PERM" "双维度配额准确计算目录实际磁盘占用 (>=32KiB)" perm_dual_quota_foreign_owner_detect

# ------------------------------------------------------------
# 3. 冒烟测试 (Smoke)
# ------------------------------------------------------------
echo ""
echo ">>> [3/4] 冒烟测试 (Smoke)"

smoke_all_scripts_help() {
    local s
    for s in scripts/rl.sh scripts/rl-ops-center.sh scripts/rl-user-quota.sh scripts/rl-user-resource.sh scripts/rl-user-create.sh scripts/rl-ssh-guard.sh; do
        bash "$s" --help >/dev/null 2>&1 || return 1
    done
    return 0
}
check_case "SMOKE" "全部核心 CLI 脚本 --help 正常返回 0" smoke_all_scripts_help

smoke_report_and_ops_outputs() {
    local o1 o2 o3 o4 o5 o6
    o1="$(bash scripts/rl-ops-center.sh report-jobs)" && [[ "$o1" == *"作业与计算负载统计"* ]] &&
        o2="$(bash scripts/rl-ops-center.sh report-high-risk)" && [[ "$o2" == *"高危敏感操作"* ]] &&
        o3="$(bash scripts/rl-ops-center.sh gpu-presets)" && [[ "$o3" == *"single-gpu"* ]] &&
        o4="$(bash scripts/rl-ops-center.sh timers-list)" && [[ "$o4" == *"backup-nightly"* ]] &&
        o5="$(bash scripts/rl-ops-center.sh backup-policy)" && [[ "$o5" == *"SHA256"* ]] &&
        o6="$(bash scripts/rl-user-quota.sh --storage-tsv)" && [[ "$o6" == *"root"* ]]
}
check_case "SMOKE" "作业统计 / GPU预设 / 定时任务 / 备份策略 / 存储TSV 冒烟通过" smoke_report_and_ops_outputs

smoke_go_tui_build_and_race() {
    (cd tui && go vet ./... && go test -race ./... >/dev/null && go build -o "$TMP_WORK/um-tui-smoke" .) &&
        [[ -x "$TMP_WORK/um-tui-smoke" ]]
}
check_case "SMOKE" "Go TUI 静态检查、-race 竞态测试与二进制构建通过" smoke_go_tui_build_and_race

# ------------------------------------------------------------
# 4. 消融测试 (Ablation — 缺失可选外部工具时优雅降级)
# ------------------------------------------------------------
echo ""
echo ">>> [4/4] 消融测试 (Ablation)"

ablation_missing_optional_tools() {
    local stub_bin="$TMP_WORK/ablation_bin"
    mkdir -p "$stub_bin"
    # 屏蔽可选工具（nvidia-smi/lspci/quota/repquota/sacct/squeue/ufw/nft/glances），验证不崩溃
    local tool
    for tool in nvidia-smi lspci quota repquota sacct squeue ufw nft glances; do
        printf '#!/bin/bash\nexit 127\n' >"$stub_bin/$tool"
        chmod +x "$stub_bin/$tool"
    done
    PATH="$stub_bin:$PATH" bash scripts/rl-ops-center.sh gpu-status >/dev/null 2>&1 &&
        PATH="$stub_bin:$PATH" bash scripts/rl-ops-center.sh report-summary >/dev/null 2>&1 &&
        PATH="$stub_bin:$PATH" bash scripts/rl-ops-center.sh report-jobs >/dev/null 2>&1 &&
        PATH="$stub_bin:$PATH" bash scripts/rl-ops-center.sh network-summary >/dev/null 2>&1 &&
        PATH="$stub_bin:$PATH" bash scripts/rl-user-quota.sh --storage-tsv >/dev/null 2>&1
}
check_case "ABLATION" "缺少 GPU/Quota/Slurm/防火墙/Glances 工具时全部优雅降级不崩溃" ablation_missing_optional_tools

ablation_backup_cleanup_retention() {
    local bdir="$TMP_WORK/backups/alice"
    mkdir -p "$bdir"
    local i
    for i in 1 2 3 4 5 6 7; do
        touch -d "$((20 - i)) days ago" "$bdir/full_2026010${i}.tar.zst"
        touch -d "$((20 - i)) days ago" "$bdir/full_2026010${i}.tar.zst.sha256"
    done
    touch "$bdir/alice_legacy.tar.zst"
    local plan
    plan=$(BACKUP_BASE="$TMP_WORK/backups" USER_MANAGER_BACKUP_RETENTION_DAYS=0 bash scripts/rl-ops-center.sh backup-cleanup alice 3) || return 1
    [[ "$plan" == *'自动策略未覆盖的归档: 1 份'* && "$plan" != *'候选:'*'alice_legacy'* ]] &&
        [[ $(grep -c '候选:' <<<"$plan") == 4 ]] &&
        [[ "$plan" == *'full_20260101.tar.zst'* && "$plan" != *'full_20260107.tar.zst'* ]] &&
        [[ "$(find "$bdir" -name '*.tar.zst' | wc -l | tr -d ' ')" == 8 ]] &&
        [[ "$(find "$bdir" -name '*.sha256' | wc -l | tr -d ' ')" == 7 ]]
}
check_case "ABLATION" "备份保留策略预览准确保留最新 3 份且不删除任何归档与校验文件" ablation_backup_cleanup_retention

sec_sudo_tightening_boundaries() {
    (
        set -u
        source "$PROJECT_ROOT/lib/common.sh"
        source "$PROJECT_ROOT/lib/config.sh"
        source "$PROJECT_ROOT/lib/access_control.sh"
        source "$PROJECT_ROOT/lib/privilege.sh"
        # 1. Path spoofing & removed GTFOBins must be rejected by whitelist
        ! priv_check_whitelist "/tmp/evil/mkdir" &&
            ! priv_check_whitelist "/usr/bin/../tmp/mkdir" &&
            ! priv_check_whitelist "edquota" &&
            ! priv_check_whitelist "visudo" &&
            ! priv_check_whitelist "-u" &&
            # 2. Catastrophic rm / credential file writes / sed exec must be rejected
            ! _priv_validate_args "rm" "-rf" "/" 2>/dev/null &&
            ! _priv_validate_args "rm" "-rf" "/etc/" 2>/dev/null &&
            ! _priv_validate_args "tee" "/etc/shadow" 2>/dev/null &&
            ! _priv_validate_args "chmod" "777" "/etc/sudoers" 2>/dev/null &&
            ! _priv_validate_args "sed" "-i" "s/a/b/e" "/tmp/x" 2>/dev/null &&
            # 3. run_privileged rejects interpreter trampolines & untrusted paths
            ! run_privileged python3 -c "print(1)" 2>/dev/null &&
            ! run_privileged perl -e "1" 2>/dev/null &&
            ! run_privileged /tmp/evil/bin 2>/dev/null &&
            # 4. run_as_user rejects root / 0 / invalid usernames
            ! run_as_user root id 2>/dev/null &&
            ! run_as_user 0 id 2>/dev/null &&
            ! run_as_user "bad;user" id 2>/dev/null
    )
}
check_case "SECURITY" "sudo 权限收紧：阻断路径伪造、GTFOBins、高危删除/凭据篡改及解释器逃逸" sec_sudo_tightening_boundaries

smoke_real_prod_bug_regressions() {
    local gpu_dir="$TMP_WORK/gpu_reg"
    local html_err
    mkdir -p "$gpu_dir"
    bash scripts/rl.sh actions >/dev/null 2>&1 &&
        bash scripts/rl-audit-query.sh --last 5 >/dev/null 2>&1 &&
        bash scripts/rl-snapshot.sh --dry-run system >/dev/null 2>&1 &&
        GPU_POLICY_DIR="$gpu_dir" HIGH_RISK_AUDIT_DIR="$TMP_WORK/audit_reg" HIGH_RISK_NOTIFY_DISABLED=1 bash scripts/rl.sh ops gpu-apply "$(id -un)" shared >/dev/null 2>&1 &&
        grep -q '^unset CUDA_VISIBLE_DEVICES$' "$gpu_dir/$(id -un).env" &&
        html_err="$(bash scripts/rl.sh ops report-export "$TMP_WORK/deny.html" 2>&1 || true)" &&
        [[ "$html_err" != *"错误: 行"* ]]
}
check_case "SMOKE" "生产 BUG 回归：actions 无参/audit-query 选项注入/snapshot profile/GPU shared/无 ERR 噪点" smoke_real_prod_bug_regressions

smoke_tui_mvu_isolation() {
    (cd "$PROJECT_ROOT/tui" && go test -race -run TestStrictMVUAndFrontendBackendIsolation ./... >/dev/null 2>&1)
}
check_case "ARCH" "TUI 严格 MVU 分层与前后端隔离（Go AST 静态验证）" smoke_tui_mvu_isolation

smoke_no_fake_hardcoded_disks() {
    local tsv rep
    tsv="$(bash scripts/rl-user-quota.sh --storage-tsv)"
    rep="$(bash scripts/rl-ops-center.sh report-quota)"
    [[ "$tsv" == *"root	/"* ]] &&
        [[ "$tsv" != *"unmounted"* ]] &&
        [[ "$rep" != *"● 未挂载"* ]]
}
check_case "SMOKE" "无 /mnt/data01-07 挂载时不显示写死的未挂载假盘符，仅展示真实挂载点" smoke_no_fake_hardcoded_disks

echo ""
echo "============================================================"
printf '  VM 全方位测试汇总: PASS=%d  FAIL=%d\n' "$PASS" "$FAIL"
echo "============================================================"
((FAIL == 0))
