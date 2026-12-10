#!/bin/bash
# rl-user-list.sh - 列出所有托管用户（支持表格、--plain 与 --json）
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

rl_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rl_project_root="$(dirname "$rl_script_dir")"

rl_usage() {
    cat <<'EOF'
用法: rl-user-list.sh [选项]

选项:
  --plain     输出简洁制表符分隔字段（适用于脚本与 TUI 解析）
  --json      输出 JSON 数组（依赖 jq）
  -h, --help  显示此帮助
EOF
}

output_mode="table"
while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
        rl_usage
        exit 0
        ;;
    --plain)
        output_mode="plain"
        shift
        ;;
    --json)
        output_mode="json"
        shift
        ;;
    *)
        break
        ;;
    esac
done

cd "$rl_project_root" || exit 1
SCRIPT_DIR="$rl_project_root"
LIB_DIR="$rl_project_root/lib"
source "$rl_project_root/lib/bootstrap.sh"

if [[ "$output_mode" == "table" ]]; then
    um_load_profile minimal
    source "$LIB_DIR/controller_user_workflows.sh"
    action_register_defaults_once
    # handler 失败（配额报告不可读等）已自行输出中文原因，
    # 这里用 || 承接避免 set -e 的 ERR trap 追加一条无信息量的裸行号提示。
    rl_action_run users.list cli "$@" || exit $?
    exit 0
fi

um_load_profile minimal
source "$LIB_DIR/user_core.sh"

emit_user_rows() {
    local u entry uid home shell status groups
    while IFS= read -r u; do
        [[ -n "$u" ]] || continue
        entry=$(getent passwd "$u" 2>/dev/null || true)
        uid=$(printf '%s' "$entry" | cut -d: -f3)
        home=$(printf '%s' "$entry" | cut -d: -f6)
        shell=$(printf '%s' "$entry" | cut -d: -f7)
        if declare -F is_user_disabled >/dev/null 2>&1 && is_user_disabled "$u"; then
            status="disabled"
        else
            status="active"
        fi
        groups=$(id -Gn "$u" 2>/dev/null | tr ' ' ',' || echo "-")
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$u" "${uid:--}" "${home:--}" "${shell:--}" "$status" "${groups:--}"
    done < <(get_managed_usernames 2>/dev/null || true)
}

if [[ "$output_mode" == "plain" ]]; then
    emit_user_rows
elif [[ "$output_mode" == "json" ]]; then
    if ! command -v jq >/dev/null 2>&1; then
        echo "错误: --json 需要 jq" >&2
        exit 1
    fi
    emit_user_rows | jq -R -s '
        split("\n")
        | map(select(length > 0))
        | map(split("\t") | {
            username: .[0],
            uid: .[1],
            home: .[2],
            shell: .[3],
            status: .[4],
            groups: .[5]
        })
    '
fi
