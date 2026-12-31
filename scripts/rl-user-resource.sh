#!/bin/bash
# rl-user-resource.sh - 管理用户 cgroup v2 资源限制
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-user-resource.sh --get <用户名>
用法: rl-user-resource.sh --effective <用户名>  # 只读 TasksMax / EffectiveTasksMax
用法: rl-user-resource.sh --set <用户名> <CPU配额> <内存限制>
用法: rl-user-resource.sh --runtime-set <用户名> <CPU配额> <内存限制>
用法: rl-user-resource.sh --runtime-reset <用户名>
用法: rl-user-resource.sh --remove <用户名>
用法: rl-user-resource.sh --ulimit-current
用法: rl-user-resource.sh --ulimit-plan <资源> <软限制> <硬限制>  # 当前用户预览，不修改配置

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
rl_cli_bootstrap "$rl_project_root" full 1
# handler 失败（缺参、非法用户名等）已自行输出中文原因，
# 这里用 || 承接避免 set -e 的 ERR trap 追加一条无信息量的裸行号提示。
case "${1:-}" in
--ulimit-current)
    (($# == 1)) || exit 2
    resource_session_ulimits
    ;;
--ulimit-plan)
    (($# == 4)) || exit 2
    resource_session_ulimit_plan "$2" "$3" "$4"
    ;;
*) rl_action_run users.resource cli "$@" || exit $? ;;
esac
