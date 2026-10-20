#!/bin/bash
# user_manager.sh - 用户与系统管理器 主程序
# 版本: v0.2.1
# 要求: Ubuntu/Debian, 已配置 user quota + rsnapshot + UFW

# 仅直接执行时启用严格模式；被 source（测试/复用）时不覆盖调用方的 shell 选项。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -Eeuo pipefail
    IFS=$'\n\t'

    # ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
    trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
fi

# === 获取脚本目录 ===
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/lib"

# === 模块引导加载 ===
# shellcheck disable=SC1091
source "$LIB_DIR/bootstrap.sh"
um_load_profile full || exit 1

# ============================================================
#  业务逻辑函数
# ============================================================

# shellcheck disable=SC1091
source "$LIB_DIR/controller_user_workflows.sh"

# ============================================================
#  子菜单（已拆分到独立控制器）
# ============================================================
# shellcheck disable=SC1091
source "$LIB_DIR/controller_submenus.sh"

# ============================================================
#  入口点
# ============================================================

# shellcheck disable=SC1091
source "$LIB_DIR/controller_main_menu.sh"

main() {
    if declare -F action_register_defaults_once >/dev/null 2>&1; then
        action_register_defaults_once
    fi

    local cli_status=0
    # set -e 下需在 || 保护中捕获返回码：2 = 无 CLI 参数，进入交互菜单
    user_manager_handle_cli "$@" || cli_status=$?
    case "$cli_status" in
    0) return 0 ;;
    2)
        # 无 CLI 参数 = 进入交互菜单；菜单需要真实终端（clear/按键读取）。
        # 非 tty 环境下提前给出明确提示，避免静默 rc=1。
        if [[ ! -t 0 || ! -t 1 ]]; then
            printf '当前环境没有交互式终端，无法进入菜单。\n请使用 scripts/rl-*.sh 独立命令，或 bash run.sh --help 查看用法。\n' >&2
            exit 1
        fi
        controller_start
        ;;
    *)
        # 非交互失败（未知参数、业务退出码）直接退出，避免 ERR trap 追加裸内部行号；
        # 用 exit 而非 return：main 顶层的非零返回会触发 ERR trap 打印无信息量的诊断。
        exit "$cli_status"
        ;;
    esac
}

user_manager_cli_init() {
    check_dependencies || return 1
    load_config || return 1
    setup_trap_handler
    return 0
}

user_manager_usage() {
    cat <<'EOF'
用法: bash user_manager.sh [--weekly-report|--send-reports|--account-health-check]

选项:
  --weekly-report          向全部托管用户发送周报（--send-reports 为兼容别名）
  --account-health-check   检查并处理到期挂起账号
  -h, --help               显示此帮助

不带参数时进入经典交互菜单（需要交互式终端）。
推荐通过 run.sh 启动，或直接调用 scripts/rl-*.sh 独立命令。
EOF
}

user_manager_handle_cli() {
    case "${1:-}" in
    --weekly-report | --send-reports)
        user_manager_cli_init || return $?
        send_all_user_reports || return $?
        return 0
        ;;
    --account-health-check)
        user_manager_cli_init || return $?
        check_expired_suspensions || return $?
        return 0
        ;;
    -h | --help)
        user_manager_usage
        return 0
        ;;
    "")
        return 2
        ;;
    *)
        # 未知参数必须显式报错并返回非零：返回 2 会被 main 当作"进入交互菜单"，
        # 在非交互场景下表现为无声 rc=1（clear 失败）。
        printf 'user_manager.sh: 未知参数: %s\n' "${1}" >&2
        user_manager_usage >&2
        return "$RL_ERR_PARAM"
        ;;
    esac
}

if [[ "${USER_MANAGER_NO_MAIN:-0}" != "1" ]]; then
    main "$@"
fi
