#!/bin/bash
# rl-user-quota.sh - 查询或设置用户磁盘配额
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-user-quota.sh --get <用户名>
用法: rl-user-quota.sh --set <用户名> <配额> [挂载点]
用法: rl-user-quota.sh --health [挂载点]  # 只读检查磁盘配额状态
用法: rl-user-quota.sh --dual <用户名>    # 双维度查询（配额计费 vs 目录实际占用含异属主）
用法: rl-user-quota.sh --storage-tsv      # 输出结构化磁盘存储 TSV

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
# handler 失败（例如 --health 检出不可读报告）已自行输出中文原因，
# 这里用 || 承接避免 set -e 的 ERR trap 追加一条无信息量的裸行号提示。
case "${1:-}" in
--dual)
    shift
    get_user_dual_usage "${1:-}" "${2:-}" "${3:-}" || exit $?
    ;;
--storage-tsv)
    get_storage_overview_tsv || exit $?
    ;;
*)
    rl_action_run users.quota cli "$@" || exit $?
    ;;
esac
