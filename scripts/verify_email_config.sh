#!/bin/bash
# verify_email_config.sh - 验证邮箱配置脚本 v1.0.0
# 用于测试邮件配置是否正确
set -Eeuo pipefail
IFS=$'\n\t'

# ERR trap：严格模式错误报告（行号 + 失败命令 + 退出码）
trap 'echo "错误: 行 $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# 参数处理：--help 必须在 SCRIPT_DIR 解析、lib source 与任何写盘动作之前早退。
# 否则 `verify_email_config.sh --help` 会真的跑校验并新建/改写 data/email_config.json。
case "${1:-}" in
-h | --help)
    cat <<'EOF'
用法: verify_email_config.sh

不带参数时校验邮箱（SMTP）配置，并可交互输入一个测试邮箱地址发送测试邮件。

选项:
  -h, --help  显示此帮助（不会创建或修改 data/email_config.json）
EOF
    exit 0
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/user_core.sh"
source "$SCRIPT_DIR/lib/email_core.sh"

draw_header "验证邮箱配置"

if validate_email_config; then
    msg_ok "邮箱配置验证通过"
    echo ""
    read_input "输入测试邮箱地址（跳过则不发送）"
    if [[ -n "$REPLY_INPUT" ]]; then
        send_password_email "test_user" "TEST-PASS-123" "$REPLY_INPUT" "配置测试"
    fi
else
    msg_err "邮箱配置验证失败"
    exit 1
fi
