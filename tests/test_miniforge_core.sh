#!/bin/bash
# test_miniforge_core.sh - Miniforge/Mamba 镜像源与 .condarc 生成测试
# shellcheck disable=SC2218,SC2123,SC2034

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

source "$SCRIPT_DIR/test_framework.sh"

setup_test_env

source "$PROJECT_ROOT/lib/common.sh"
source "$PROJECT_ROOT/lib/config.sh"
source "$PROJECT_ROOT/lib/miniforge_core.sh"

# priv_chown 需要 root；本套件只验证生成的 .condarc 内容，故替换为 no-op。
priv_chown() { return 0; }

# 读取 config.sh 在给定环境变量下解析出的镜像基址
# 第 2 个参数为可选的告警输出文件（config.sh 的校验提示走 stderr）
resolve_mirror() {
    local env_value="$1"
    local err_file="${2:-/dev/null}"
    env USER_MANAGER_CONDA_MIRROR="$env_value" bash -c '
        set -uo pipefail
        source "'"$PROJECT_ROOT"'/lib/config.sh" >/dev/null 2>"$1"
        printf "%s" "${CONDA_MIRROR_BASE:-}"
    ' _ "$err_file"
}

test_suite_start "Miniforge Core"

# ---------------------------------------------------------------------------
# 镜像源基址解析
# ---------------------------------------------------------------------------
test_start "镜像基址默认为教育网联合镜像站"
assert_equals "https://mirrors.cernet.edu.cn/anaconda" "${CONDA_MIRROR_BASE:-}" \
    "默认镜像源必须是 mirrors.cernet.edu.cn"

test_start "USER_MANAGER_CONDA_MIRROR 覆盖生效"
assert_equals "https://mirror.example.org/conda" \
    "$(resolve_mirror 'https://mirror.example.org/conda')" \
    "环境变量覆盖未生效"

test_start "镜像基址结尾斜杠被规范化"
assert_equals "https://mirror.example.org/conda" \
    "$(resolve_mirror 'https://mirror.example.org/conda/')" \
    "结尾斜杠未去除，会拼出双斜杠路径"

test_start "非 https 的镜像地址被拒绝并回退默认"
invalid_log="$TEST_TMPDIR/mirror-invalid.log"
invalid_out="$(resolve_mirror 'http://mirror.example.org/conda' "$invalid_log")"
assert_equals "https://mirrors.cernet.edu.cn/anaconda" "$invalid_out" \
    "http 镜像未回退默认"

test_start "含空白的镜像地址被拒绝并回退默认"
assert_equals "https://mirrors.cernet.edu.cn/anaconda" \
    "$(resolve_mirror 'https://mirror example.org/conda')" \
    "含空白的镜像地址未回退默认"

test_start "非法镜像地址有明确告警输出"
invalid_warn="$(cat "$invalid_log" 2>/dev/null)"
if [[ "$invalid_warn" == *"USER_MANAGER_CONDA_MIRROR"* ]] && [[ "$invalid_warn" == *"无效"* ]]; then
    test_pass
else
    test_fail "非法镜像地址未给出告警: $invalid_warn"
fi

# ---------------------------------------------------------------------------
# .condarc 生成
# ---------------------------------------------------------------------------
generate_condarc() {
    local target_dir="$1"
    local mirror="${2:-}"
    mkdir -p "$target_dir"
    CONDARC_TEMPLATE="$TEST_TMPDIR/no-such-condarc-template"
    local out
    if [[ -n "$mirror" ]]; then
        out="$(CONDA_MIRROR_BASE="$mirror" configure_condarc_for_user "$(id -un)" "$target_dir" 2>&1)"
    else
        out="$(configure_condarc_for_user "$(id -un)" "$target_dir" 2>&1)"
    fi
    printf '%s' "$out"
}

test_start ".condarc 使用当前配置的镜像源"
condarc_dir="$TEST_TMPDIR/condarc-default"
generate_condarc "$condarc_dir" >/dev/null
condarc_body="$(cat "$condarc_dir/.condarc" 2>/dev/null)"
if [[ "$condarc_body" == *"https://mirrors.cernet.edu.cn/anaconda/pkgs/main"* ]] &&
    [[ "$condarc_body" == *"https://mirrors.cernet.edu.cn/anaconda/cloud"* ]] &&
    [[ "$condarc_body" == *"bioconda: https://mirrors.cernet.edu.cn/anaconda/cloud"* ]]; then
    test_pass
else
    test_fail ".condarc 未使用当前镜像源: $condarc_body"
fi

test_start ".condarc 不再包含已下线的旧镜像域名"
if [[ "$condarc_body" != *"mirrors.ustc.edu.cn"* ]]; then
    test_pass
else
    test_fail ".condarc 仍包含旧镜像域名: $condarc_body"
fi

test_start "覆盖镜像源后 .condarc 同步切换"
condarc_dir_override="$TEST_TMPDIR/condarc-override"
generate_condarc "$condarc_dir_override" "https://mirror.example.org/conda" >/dev/null
condarc_override_body="$(cat "$condarc_dir_override/.condarc" 2>/dev/null)"
if [[ "$condarc_override_body" == *"https://mirror.example.org/conda/pkgs/main"* ]] &&
    [[ "$condarc_override_body" != *"mirrors.cernet.edu.cn"* ]]; then
    test_pass
else
    test_fail "覆盖镜像源未生效: $condarc_override_body"
fi

test_start ".condarc 保留 defaults/conda-forge/bioconda 频道声明"
if [[ "$condarc_body" == *"  - defaults"* ]] &&
    [[ "$condarc_body" == *"  - conda-forge"* ]] &&
    [[ "$condarc_body" == *"  - bioconda"* ]] &&
    [[ "$condarc_body" == *"auto_activate_base: false"* ]]; then
    test_pass
else
    test_fail ".condarc 频道声明缺失: $condarc_body"
fi

cleanup_test_env
test_suite_end
