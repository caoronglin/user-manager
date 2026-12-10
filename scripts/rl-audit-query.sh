#!/bin/bash
# rl-audit-query.sh - 查询审计日志
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-audit-query.sh [操作类型] [用户名] [日期范围]

日期范围格式: YYYY-MM-DD 或 YYYY-MM-DD:YYYY-MM-DD
选项:
  -h, --help  显示此帮助
EOF
}

[[ "${1:-}" == "--help" || "${1:-}" == "-h" ]] && {
    rl_usage
    exit 0
}
# shellcheck source=lib/cli_common.sh
source "$rl_project_root/lib/cli_common.sh"
rl_cli_bootstrap "$rl_project_root" minimal 1
# handler 失败（参数非预期等）已由内部逻辑给出诊断，
# 这里用 || 承接避免 set -e 的 ERR trap 追加一条无信息量的裸行号提示。
rl_action_run audit.query cli "$@" || exit $?
