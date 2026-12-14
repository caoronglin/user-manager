#!/bin/bash
# test_scripts.sh - 独立脚本入口测试
set -uo pipefail

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$rl_script_dir")"

rl_shell_files=()
rl_shell_list_error=""
rl_shell_list_file=""

if command -v git >/dev/null 2>&1 &&
    git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
    rl_shell_list_file="$(mktemp)" &&
    git -C "$PROJECT_ROOT" ls-files -z -- \
        run.sh \
        user_manager.sh \
        verify_fixes.sh \
        'scripts/*.sh' \
        'lib/*.sh' \
        'tests/*.sh' >"$rl_shell_list_file" 2>/dev/null; then
    while IFS= read -r -d '' rl_file; do
        # 工作区中已删除/尚未提交删除的 Git 跟踪文件不参与静态检查。
        [[ -f "$PROJECT_ROOT/$rl_file" ]] || continue
        case "$rl_file" in
        lib/tui_core.sh | lib/tui_*.sh | lib/ui_*.sh | tests/test_tui_*.sh)
            continue
            ;;
        esac
        rl_shell_files+=("$rl_file")
    done <"$rl_shell_list_file"
fi

# 当仓库尚未提交或以归档形式运行时，回退到工作区文件枚举。
if ((${#rl_shell_files[@]} == 0)); then
    while IFS= read -r rl_abs; do
        [[ -f "$rl_abs" ]] || continue
        rl_file="${rl_abs#"$PROJECT_ROOT/"}"
        case "$rl_file" in
        lib/tui_core.sh | lib/tui_*.sh | lib/ui_*.sh | tests/test_tui_*.sh)
            continue
            ;;
        esac
        rl_shell_files+=("$rl_file")
    done < <(
        for rl_cand in \
            "$PROJECT_ROOT/run.sh" \
            "$PROJECT_ROOT/user_manager.sh" \
            "$PROJECT_ROOT/verify_fixes.sh" \
            "$PROJECT_ROOT"/scripts/*.sh \
            "$PROJECT_ROOT"/lib/*.sh \
            "$PROJECT_ROOT"/tests/*.sh; do
            [[ -f "$rl_cand" ]] && printf '%s\n' "$rl_cand"
        done
    )
    if ((${#rl_shell_files[@]} == 0)); then
        rl_shell_list_error="未找到可检查的 Shell 文件"
    fi
fi

if [[ -n "$rl_shell_list_file" ]]; then
    rm -f -- "$rl_shell_list_file"
fi

source "$rl_script_dir/test_framework.sh"

test_suite_start "Standalone Scripts"

test_start "setup_test_env 保留 mktemp 失败状态"
rl_setup_test_env_output=$(bash -c '
    source "$1" || exit 90
    declare -F setup_test_env >/dev/null || exit 91
    mktemp() { return 73; }
    setup_test_env
' _ "$PROJECT_ROOT/tests/test_framework.sh" 2>&1)
rl_setup_test_env_status=$?
if ((rl_setup_test_env_status == 1)); then
    test_pass
elif ((rl_setup_test_env_status == 0)); then
    test_fail "setup_test_env 掩盖了 mktemp 失败（输出: $rl_setup_test_env_output）"
else
    test_fail "测试前置条件失败，退出码为 $rl_setup_test_env_status（输出: $rl_setup_test_env_output）"
fi

test_start "非 TUI 项目 Shell 文件通过 bash -n"
rl_syntax_failure=""
if [[ -n "$rl_shell_list_error" ]]; then
    rl_syntax_failure="$rl_shell_list_error"
else
    for rl_file in "${rl_shell_files[@]}"; do
        if ! rl_syntax_output=$(bash -n "$PROJECT_ROOT/$rl_file" 2>&1); then
            rl_syntax_failure="$rl_file: $rl_syntax_output"
            break
        fi
    done
fi

if [[ -z "$rl_syntax_failure" ]]; then
    test_pass
else
    test_fail "$rl_syntax_failure"
fi

# 全量 ShellCheck warning 门禁默认不随 P1 运行（CI 已有独立 ShellCheck job），
# 需要时用 UM_INCLUDE_LINT=1 或 run_regression.sh --include-lint 显式开启。
if [[ "${UM_INCLUDE_LINT:-0}" == "1" ]]; then
    test_start "非 TUI 项目 Shell 文件通过 ShellCheck warning 门禁"
    if ! command -v shellcheck >/dev/null 2>&1; then
        test_fail "shellcheck 不可用"
    elif [[ -n "$rl_shell_list_error" ]]; then
        test_fail "$rl_shell_list_error"
    elif rl_shellcheck_output=$(
        cd "$PROJECT_ROOT" || exit 1
        shellcheck -x -S warning --format=gcc "${rl_shell_files[@]}" 2>&1
    ); then
        test_pass
    else
        rl_shellcheck_rc=$?
        test_fail "shellcheck 退出码 $rl_shellcheck_rc: $rl_shellcheck_output"
    fi
fi

for rl_script in rl rl-doctor rl-ssh-guard rl-user-manage rl-user-list rl-user-create rl-user-quota rl-user-resource rl-mail-test rl-backup-run rl-audit-query rl-smb-manage rl-action-list rl-hosts rl-remote-entry; do
    test_start "scripts/$rl_script.sh 存在且可执行"
    if [[ -x "$PROJECT_ROOT/scripts/$rl_script.sh" ]]; then
        test_pass
    else
        test_fail "scripts/$rl_script.sh 不存在或不可执行"
    fi
done

for rl_help_script in rl rl-doctor rl-ssh-guard rl-user-manage; do
    test_start "scripts/${rl_help_script}.sh --help 退出码为 0"
    if bash "$PROJECT_ROOT/scripts/${rl_help_script}.sh" --help >/dev/null 2>&1; then
        test_pass
    else
        test_fail "${rl_help_script}.sh --help 返回非零"
    fi
done

test_start "scripts/rl-user-list.sh --help 退出码为 0"
if bash "$PROJECT_ROOT/scripts/rl-user-list.sh" --help >/dev/null 2>&1; then
    test_pass
else
    test_fail "rl-user-list.sh --help 返回非零"
fi

test_start "scripts/rl-system-overview.sh 存在且可执行"
if [[ -x "$PROJECT_ROOT/scripts/rl-system-overview.sh" ]]; then
    test_pass
else
    test_fail "scripts/rl-system-overview.sh 不存在或不可执行"
fi

test_start "scripts/rl-system-overview.sh --help 退出码为 0"
if bash "$PROJECT_ROOT/scripts/rl-system-overview.sh" --help >/dev/null 2>&1; then
    test_pass
else
    test_fail "rl-system-overview.sh --help 返回非零"
fi

test_start "scripts/rl-smb-manage.sh --help 退出码为 0"
if bash "$PROJECT_ROOT/scripts/rl-smb-manage.sh" --help >/dev/null 2>&1; then
    test_pass
else
    test_fail "rl-smb-manage.sh --help 返回非零"
fi

test_start "scripts/rl-action-list.sh --help 退出码为 0"
if bash "$PROJECT_ROOT/scripts/rl-action-list.sh" --help >/dev/null 2>&1; then
    test_pass
else
    test_fail "rl-action-list.sh --help 返回非零"
fi

test_start "未跟踪的远程基础 Shell 文件显式通过语法门禁"
remote_shell_files=(
    lib/host_inventory.sh lib/host_probe_core.sh lib/host_provider.sh lib/execution_plan.sh
    scripts/rl-hosts.sh scripts/rl-remote-entry.sh
    tests/test_host_inventory.sh tests/test_host_provider.sh tests/test_execution_plan.sh tests/test_remote_cli.sh
)
remote_syntax_failure=""
for rl_file in "${remote_shell_files[@]}"; do
    if [[ ! -f "$PROJECT_ROOT/$rl_file" ]] || ! bash -n "$PROJECT_ROOT/$rl_file"; then
        remote_syntax_failure="$rl_file"
        break
    fi
done
if [[ -z "$remote_syntax_failure" ]]; then
    test_pass
else test_fail "远程基础文件语法失败或缺失: $remote_syntax_failure"; fi

# ============================================================
# run.sh / user_manager.sh 参数契约（未知参数不得静默进入菜单）
# ============================================================

test_start "run.sh 未知参数打印用法并以 2 退出"
rl_run_unknown_out="$(mktemp)"
rl_run_unknown_err="$(mktemp)"
rl_run_unknown_rc=0
bash "$PROJECT_ROOT/run.sh" --bogus </dev/null >"$rl_run_unknown_out" 2>"$rl_run_unknown_err" || rl_run_unknown_rc=$?
rl_run_unknown_out_text="$(<"$rl_run_unknown_out")"
rl_run_unknown_err_text="$(<"$rl_run_unknown_err")"
rm -f -- "$rl_run_unknown_out" "$rl_run_unknown_err"
if ((rl_run_unknown_rc == 2)) && [[ "$rl_run_unknown_err_text" == *"用法"* ]]; then
    test_pass
else
    test_fail "run.sh --bogus 期望 rc=2 且 stderr 含用法，实际 rc=$rl_run_unknown_rc stdout=[$rl_run_unknown_out_text] stderr=[$rl_run_unknown_err_text]"
fi

test_start "run.sh 模式参数后的未知参数同样以 2 退出"
rl_run_mode_unknown_rc=0
rl_run_mode_unknown_err="$(bash "$PROJECT_ROOT/run.sh" --cli --bogus </dev/null 2>&1 >/dev/null)" || rl_run_mode_unknown_rc=$?
if ((rl_run_mode_unknown_rc == 2)) && [[ "$rl_run_mode_unknown_err" == *"用法"* ]]; then
    test_pass
else
    test_fail "run.sh --cli --bogus 期望 rc=2 且 stderr 含用法，实际 rc=$rl_run_mode_unknown_rc stderr=[$rl_run_mode_unknown_err]"
fi

test_start "run.sh --cli --help 打印用法到 stdout 并以 0 退出"
rl_run_cli_help_out="$(mktemp)"
rl_run_cli_help_rc=0
bash "$PROJECT_ROOT/run.sh" --cli --help </dev/null >"$rl_run_cli_help_out" 2>/dev/null || rl_run_cli_help_rc=$?
rl_run_cli_help_text="$(<"$rl_run_cli_help_out")"
rm -f -- "$rl_run_cli_help_out"
if ((rl_run_cli_help_rc == 0)) && [[ "$rl_run_cli_help_text" == *"用法"* ]]; then
    test_pass
else
    test_fail "run.sh --cli --help 期望 rc=0 且 stdout 含用法，实际 rc=$rl_run_cli_help_rc stdout=[$rl_run_cli_help_text]"
fi

test_start "run.sh --tui --help 只打印用法，不启动 TUI"
rl_run_tui_help_out="$(mktemp)"
rl_run_tui_help_err="$(mktemp)"
rl_run_tui_help_rc=0
TERM=dumb timeout 5 bash "$PROJECT_ROOT/run.sh" --tui --help </dev/null >"$rl_run_tui_help_out" 2>"$rl_run_tui_help_err" || rl_run_tui_help_rc=$?
rl_run_tui_help_out_text="$(<"$rl_run_tui_help_out")"
rl_run_tui_help_err_text="$(<"$rl_run_tui_help_err")"
rm -f -- "$rl_run_tui_help_out" "$rl_run_tui_help_err"
if ((rl_run_tui_help_rc == 0)) && [[ "$rl_run_tui_help_out_text" == *"用法"* ]] &&
    [[ "$rl_run_tui_help_out_text$rl_run_tui_help_err_text" != *"无法回退到经典 CLI"* ]]; then
    test_pass
else
    test_fail "run.sh --tui --help 期望 rc=0 且不启动 TUI，实际 rc=$rl_run_tui_help_rc stdout=[$rl_run_tui_help_out_text] stderr=[$rl_run_tui_help_err_text]"
fi

test_start "run.sh --help 保持 rc=0 且 stdout 含用法"
rl_run_help_rc=0
rl_run_help_out="$(bash "$PROJECT_ROOT/run.sh" --help </dev/null 2>/dev/null)" || rl_run_help_rc=$?
if ((rl_run_help_rc == 0)) && [[ "$rl_run_help_out" == *"用法"* ]]; then
    test_pass
else
    test_fail "run.sh --help 期望 rc=0 且 stdout 含用法，实际 rc=$rl_run_help_rc stdout=[$rl_run_help_out]"
fi

test_start "run.sh 保留 user_manager.sh 既有 CLI 参数透传"
rl_run_stub_dir="$(mktemp -d)"
rl_run_stub_status=1
if mkdir -p "$rl_run_stub_dir/bin"; then
    cat >"$rl_run_stub_dir/bin/bash" <<'RL_RUN_STUB'
#!/bin/bash
printf '%s\n' "$@" >"$RUN_SH_CAPTURE_FILE"
RL_RUN_STUB
    chmod 700 "$rl_run_stub_dir/bin/bash"
    rl_run_capture="$rl_run_stub_dir/cli.args"
    if RUN_SH_CAPTURE_FILE="$rl_run_capture" PATH="$rl_run_stub_dir/bin:$PATH" \
        /bin/bash "$PROJECT_ROOT/run.sh" --cli --weekly-report &&
        [[ "$(<"$rl_run_capture")" == $'user_manager.sh\n--weekly-report' ]]; then
        rl_run_stub_status=0
    fi
fi
rm -rf -- "$rl_run_stub_dir"
if ((rl_run_stub_status == 0)); then
    test_pass
else
    test_fail "run.sh --cli --weekly-report 未透传给 user_manager.sh"
fi

test_start "user_manager.sh 未知参数给出明确错误而非静默失败"
rl_um_unknown_rc=0
rl_um_unknown_err="$(bash "$PROJECT_ROOT/user_manager.sh" --bogus </dev/null 2>&1 >/dev/null)" || rl_um_unknown_rc=$?
if ((rl_um_unknown_rc != 0)) && [[ "$rl_um_unknown_err" == *"未知参数"* ]]; then
    test_pass
else
    test_fail "user_manager.sh --bogus 期望非零退出且提示未知参数，实际 rc=$rl_um_unknown_rc stderr=[$rl_um_unknown_err]"
fi

test_start "user_manager.sh --help 打印用法并以 0 退出"
rl_um_help_rc=0
rl_um_help_out="$(bash "$PROJECT_ROOT/user_manager.sh" --help </dev/null 2>/dev/null)" || rl_um_help_rc=$?
if ((rl_um_help_rc == 0)) && [[ "$rl_um_help_out" == *"用法"* ]]; then
    test_pass
else
    test_fail "user_manager.sh --help 期望 rc=0 且 stdout 含用法，实际 rc=$rl_um_help_rc stdout=[$rl_um_help_out]"
fi

# ============================================================
# 缺参路径不应追加 ERR trap 的裸内部行号
# ============================================================
for rl_noise_script in rl-user-resource rl-user-create rl-backup-run rl-mail-test rl-user-quota; do
    test_start "scripts/$rl_noise_script.sh 缺参时 stderr 无 ERR trap 裸行"
    rl_noise_rc=0
    rl_noise_err="$(bash "$PROJECT_ROOT/scripts/$rl_noise_script.sh" </dev/null 2>&1 >/dev/null)" || rl_noise_rc=$?
    if ((rl_noise_rc != 0)) && [[ "$rl_noise_err" != *"错误: 行 "* ]]; then
        test_pass
    else
        test_fail "$rl_noise_script.sh 缺参: rc=$rl_noise_rc stderr=[$rl_noise_err]"
    fi
done

# ============================================================
# help 文本与入口
# ============================================================
for rl_help_script in rl-user-quota rl-user-resource rl-chpasswd verify_email_config; do
    test_start "scripts/$rl_help_script.sh --help 输出正常（无字面 \\n 换行）且 rc=0"
    rl_help_rc=0
    rl_help_out="$(bash "$PROJECT_ROOT/scripts/$rl_help_script.sh" --help </dev/null 2>/dev/null)" || rl_help_rc=$?
    if ((rl_help_rc == 0)) && [[ "$rl_help_out" == *"用法"* ]] &&
        [[ "$rl_help_out" != *'\n用法'* ]]; then
        test_pass
    else
        test_fail "$rl_help_script.sh --help 异常: rc=$rl_help_rc stdout=[$rl_help_out]"
    fi
done

# ============================================================
# 无参数 + 非交互终端：必须给出明确提示，不能静默 rc=1
# ============================================================
test_start "run.sh 无参数且无交互终端时给出明确提示"
rl_run_notty_rc=0
rl_run_notty_err="$(bash "$PROJECT_ROOT/run.sh" </dev/null 2>&1 >/dev/null)" || rl_run_notty_rc=$?
if ((rl_run_notty_rc != 0)) && [[ "$rl_run_notty_err" == *"交互式终端"* ]] &&
    [[ "$rl_run_notty_err" != *"错误: 行 "* ]]; then
    test_pass
else
    test_fail "run.sh 无参数非交互场景静默失败: rc=$rl_run_notty_rc stderr=[$rl_run_notty_err]"
fi

test_start "user_manager.sh 无参数且无交互终端时给出明确提示"
rl_um_notty_rc=0
rl_um_notty_err="$(bash "$PROJECT_ROOT/user_manager.sh" </dev/null 2>&1 >/dev/null)" || rl_um_notty_rc=$?
if ((rl_um_notty_rc != 0)) && [[ "$rl_um_notty_err" == *"交互式终端"* ]] &&
    [[ "$rl_um_notty_err" != *"错误: 行 "* ]]; then
    test_pass
else
    test_fail "user_manager.sh 无参数非交互场景静默失败: rc=$rl_um_notty_rc stderr=[$rl_um_notty_err]"
fi

test_suite_end
