#!/bin/bash
# run.sh - 用户管理统一主线入口
# 默认启动 Bubble Tea 全屏 TUI；支持子命令直达 (scripts/rl.sh) 与 --cli 经典界面
set -Eeuo pipefail
IFS=$'\n\t'
# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

run_usage() {
    cat <<'EOF'
用法: bash run.sh [--tui|--no-tui|--cli] [子命令|user_manager.sh 参数]

交互模式（无子命令）:
  (默认)      启动 Bubble Tea 全屏 TUI（支持回退到经典终端，需交互式终端）
  --tui       显式强制启动 TUI（非交互终端退出码 3）
  --no-tui    明确选择经典 CLI（兼容别名）
  --cli       明确选择经典 CLI（兼容别名）
  -h, --help  显示此帮助

统一运维子命令（直达 scripts/rl.sh）:
  doctor [--json]                   系统与依赖体检
  user <list|create|info|disable|enable|passwd|delete|quota|resource> ...
  backup <run|status|list|verify|schedules|all> ...
  ssh <status|summary|failures|check|record-failure|unban|configure-banner|configure-policy> ...
  smb / quota / resource / audit / hosts / actions / overview / mail / report / gpu / ops

由 user_manager.sh 处理的非交互入口:
  --weekly-report          向全部托管用户发送周报（--send-reports 为兼容别名）
  --account-health-check   检查并处理到期挂起账号
EOF
}

_run_is_rl_subcommand() {
    case "${1:-}" in
    doctor | overview | user | users | backup | ssh | security | smb | quota | resource | audit | hosts | actions | mail | report | gpu | ops | tui | cli)
        return 0
        ;;
    *)
        return 1
        ;;
    esac
}

# 若首参数是统一 CLI 子命令，直接透传给 scripts/rl.sh
if _run_is_rl_subcommand "${1:-}"; then
    exec bash scripts/rl.sh "$@"
fi

# 参数预检：先整体扫描一次，避免"未知选项静默落进主菜单"和"--cli --help 无输出"。
run_want_help=0
run_mode=""
run_has_um_batch_flag=0
declare -a run_forward_args=()

for run_arg in "$@"; do
    case "$run_arg" in
    -h | --help)
        run_want_help=1
        ;;
    --tui)
        run_mode="tui"
        ;;
    --no-tui | --cli)
        run_mode="cli"
        ;;
    --weekly-report | --send-reports | --account-health-check)
        run_has_um_batch_flag=1
        run_forward_args+=("$run_arg")
        ;;
    -*)
        printf 'run.sh: 未知参数: %s\n' "$run_arg" >&2
        run_usage >&2
        exit 2
        ;;
    *)
        run_forward_args+=("$run_arg")
        ;;
    esac
done

if ((run_want_help == 1)); then
    run_usage
    exit 0
fi

if [[ "$run_mode" == "cli" ]] || ((run_has_um_batch_flag == 1)); then
    if ((${#run_forward_args[@]} > 0)); then
        exec bash user_manager.sh "${run_forward_args[@]}"
    fi
    exec bash user_manager.sh
fi

if [[ "$run_mode" == "tui" ]]; then
    if ((${#run_forward_args[@]} > 0)); then
        exec bash tui_manager.sh "${run_forward_args[@]}"
    fi
    exec bash tui_manager.sh
fi

# 默认入口：启动全屏 Bubble Tea TUI（非交互终端直接给出清晰错误）
if [[ ! -t 0 || ! -t 1 ]]; then
    printf '错误: 未检测到交互式终端 (TTY)，无法启动交互式界面；请改用 bash run.sh doctor 或 bash scripts/rl.sh\n' >&2
    exit 1
fi

if ((${#run_forward_args[@]} > 0)); then
    exec bash tui_manager.sh "${run_forward_args[@]}"
fi
exec bash tui_manager.sh
