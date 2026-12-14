#!/bin/bash
# rl-user-create.sh - 创建托管用户
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-user-create.sh <用户名> <--password-stdin|密码> <主目录> [--miniforge]

选项:
  --password-stdin  从标准输入读取密码（推荐，避免密码暴露在进程命令行 argv 中）
  --miniforge       自动为用户配置 Miniforge/Mamba 环境
  -h, --help        显示此帮助
EOF
}

[[ "${1:-}" == "--help" || "${1:-}" == "-h" ]] && {
    rl_usage
    exit 0
}
# shellcheck source=lib/cli_common.sh
source "$rl_project_root/lib/cli_common.sh"
rl_cli_bootstrap "$rl_project_root" full 1
# handler 失败（缺参等）已自行输出中文原因，
# 这里用 || 承接避免 set -e 的 ERR trap 追加一条无信息量的裸行号提示。
rl_action_run users.create cli "$@" || exit $?
