#!/bin/bash
# run.sh - 用户管理主线入口
# 默认进入 noTUI/CLI 经典界面；--tui 显式进入 TUI
set -Eeuo pipefail
IFS=$'\n\t'
# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

run_usage() {
    cat <<'EOF'
用法: bash run.sh [--tui|--no-tui|--cli] [user_manager.sh 参数]

  --tui       在支持全屏 ANSI 的交互终端中启动 TUI。
  --no-tui    明确选择经典 CLI（兼容别名）。
  --cli       明确选择经典 CLI（兼容别名）。
  -h, --help  显示此帮助。

由 user_manager.sh 处理的非交互入口（可直接跟在模式参数之后）:
  --weekly-report          向全部托管用户发送周报（--send-reports 为兼容别名）
  --account-health-check   检查并处理到期挂起账号

未知的 -* 选项会打印此用法到 stderr 并以退出码 2 结束，不会进入交互菜单。
若 --tui 所在会话没有交互式 stdin/stdout，脚本不会启动菜单；请改用独立 scripts/rl-*.sh 命令。
EOF
}

# 参数预检：先整体扫描一次，避免"未知选项静默落进主菜单"和"--cli --help 无输出"。
# -h/--help 可以出现在任意位置（含模式参数之后），且 --tui --help 不会启动 TUI。
# 白名单 = 本脚本的模式参数 + user_manager.sh 的既有非交互入口 + 帮助；
# 其余 -* 一律判为未知参数；非 -* 的位置参数原样透传给下游。
run_want_help=0
for run_arg in "$@"; do
    case "$run_arg" in
    -h | --help)
        run_want_help=1
        ;;
    --tui | --no-tui | --cli | --weekly-report | --send-reports | --account-health-check)
        ;;
    -*)
        printf 'run.sh: 未知参数: %s\n' "$run_arg" >&2
        run_usage >&2
        exit 2
        ;;
    *)
        ;;
    esac
done

if ((run_want_help)); then
    run_usage
    exit 0
fi

case "${1:-}" in
--tui)
    shift
    # shellcheck source=lib/tui_core.sh
    source "$(dirname "${BASH_SOURCE[0]}")/lib/tui_core.sh"
    if tui_terminal_supported; then
        exec bash tui_manager.sh "$@"
    fi
    if ! tui_terminal_is_interactive; then
        printf '当前终端不支持全屏 TUI（%s），且没有交互式 stdin/stdout，无法回退到经典 CLI。请改用 scripts/rl-*.sh 独立命令。\n' "$TUI_TERMINAL_REASON" >&2
        exit 3
    fi
    printf '当前终端不支持全屏 TUI（%s），已回退到经典 CLI。可使用 TERM=xterm-256color 的交互终端后重试。\n' "$TUI_TERMINAL_REASON" >&2
    exec bash user_manager.sh "$@"
    ;;
--no-tui | --cli)
    shift
    exec bash user_manager.sh "$@"
    ;;
# -h/--help 已由上方的参数预检统一处理（任意位置都打印用法并 exit 0），此处无需分支。
esac

exec bash user_manager.sh "$@"
