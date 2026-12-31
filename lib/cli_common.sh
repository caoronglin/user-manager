#!/bin/bash
# cli_common.sh - CLI 入口脚本公共组件（统一引导、严格错误处理、ANSI 清洗与安全校验）

rl_cli_install_err_trap() {
    trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
}

rl_cli_bootstrap() {
    local project_root="$1"
    local profile="${2:-full}"
    local register_actions="${3:-1}"

    cd "$project_root" || return 1
    export SCRIPT_DIR="$project_root"
    export LIB_DIR="$project_root/lib"
    # shellcheck source=lib/bootstrap.sh
    source "$project_root/lib/bootstrap.sh"
    um_load_profile "$profile"
    if [[ "$register_actions" == "1" ]] && declare -F action_register_defaults_once >/dev/null 2>&1; then
        action_register_defaults_once
    fi
}

rl_cli_strip_ansi() {
    sed -E 's/\x1B\[[0-9;]*[[:alpha:]]//g'
}

rl_cli_valid_username() {
    local username="${1:-}"
    [[ -n "$username" && "$username" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,30}$ ]]
}

rl_cli_validate_markdown_export_path() {
    local target="${1:-}"
    if [[ "$target" == *$'\n'* || "$target" == *$'\r'* || "$target" == *".."* ]]; then
        echo "错误: 导出路径包含非法字符或相对穿越符号" >&2
        return 1
    fi
    case "${target,,}" in
    *.html | *.htm)
        echo "错误: 运维报告已收敛为 TUI/Markdown 纯文本模式，不支持导出独立 HTML" >&2
        return 1
        ;;
    esac
    return 0
}
