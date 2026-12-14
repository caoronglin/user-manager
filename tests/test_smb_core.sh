#!/bin/bash
# test_smb_core.sh - SMB/Samba 同步核心测试
# shellcheck disable=SC2218,SC2123,SC2034

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

source "$SCRIPT_DIR/test_framework.sh"

setup_test_env

source "$PROJECT_ROOT/lib/common.sh"
source "$PROJECT_ROOT/lib/config.sh"
source "$PROJECT_ROOT/lib/smb_core.sh"

rl_smb_bin_dir="$TEST_TMPDIR/bin"
rl_smb_log="$TEST_TMPDIR/smb_calls.log"
mkdir -p "$rl_smb_bin_dir"
: >"$rl_smb_log"

cat >"$rl_smb_bin_dir/smbpasswd" <<'EOS'
#!/bin/bash
exit 0
EOS
chmod +x "$rl_smb_bin_dir/smbpasswd"

old_path="$PATH"
export PATH="$rl_smb_bin_dir:$PATH"

# Stub priv_smbpasswd: first call (-s) fails, second call (-a -s) succeeds
# Controlled by RL_SMBPASSWD_MODE: "existing" = -s succeeds, "new" = -s fails then -a -s succeeds, "fail" = both fail
priv_smbpasswd() {
    printf 'smbpasswd %s\n' "$*" >>"$rl_smb_log"
    local rl_lines=0
    # 只有修改密码的调用（-s / -a -s）会从 stdin 接收密码；其余调用不能消费继承的 stdin。
    if [[ "$*" == "-s "* || "$*" == "-a -s "* ]]; then
        while IFS= read -r _; do
            rl_lines=$((rl_lines + 1))
        done
        if ((rl_lines > 0)); then
            printf 'stdin-lines:%s\n' "$rl_lines" >>"$rl_smb_log"
        fi
    fi
    local mode="${RL_SMBPASSWD_MODE:-existing}"
    local rc="${RL_SMBPASSWD_RC:-0}"
    if [[ "$rc" != "0" ]]; then
        return "$rc"
    fi
    if [[ "$*" == "-s "* ]]; then
        [[ "$mode" == "existing" ]] && return 0
        return 1
    fi
    if [[ "$*" == "-a -s "* ]]; then
        [[ "$mode" == "new" || "$mode" == "fail" ]] && [[ "$mode" != "fail" ]] && return 0
        return 1
    fi
    if [[ "$*" == "-d "* || "$*" == "-e "* ]]; then
        return "${RL_SMBPASSWD_DISABLE_RC:-0}"
    fi
    return 0
}

msg_err() { printf 'ERR:%s\n' "$*"; }
msg_warn() { printf 'WARN:%s\n' "$*"; }

test_suite_start "SMB Core"

test_start "smb_set_password: 无 smbpasswd 时跳过且不调用特权命令"
: >"$rl_smb_log"
no_smb_bin_dir="$TEST_TMPDIR/no-smb-bin"
mkdir -p "$no_smb_bin_dir"
smb_stderr_file="$TEST_TMPDIR/smb_set_password.stderr"
: >"$smb_stderr_file"
PATH="$no_smb_bin_dir"
if smb_set_password alice 'Secret123!' >/dev/null 2>"$smb_stderr_file" && [[ ! -s "$rl_smb_log" ]] && [[ ! -s "$smb_stderr_file" ]]; then
    test_pass
else
    test_fail "无 smbpasswd 时应跳过 SMB 同步且无输出，stderr: $(<"$smb_stderr_file")"
fi
PATH="$rl_smb_bin_dir:$old_path"

test_start "smb_set_password: 已有 SMB 用户时调用 smbpasswd -s"
: >"$rl_smb_log"
RL_SMBPASSWD_MODE=existing
unset RL_SMBPASSWD_RC
if smb_set_password alice 'Secret123!' >/dev/null 2>&1 &&
    grep -q '^smbpasswd -s alice$' "$rl_smb_log" &&
    grep -q '^stdin-lines:2$' "$rl_smb_log" &&
    ! grep -q '^-a -s' "$rl_smb_log"; then
    test_pass
else
    test_fail "已有 SMB 用户时未调用 smbpasswd -s，日志: $(cat "$rl_smb_log")"
fi

test_start "smb_set_password: 新 SMB 用户时回退到 smbpasswd -a -s"
: >"$rl_smb_log"
RL_SMBPASSWD_MODE=new
if smb_set_password alice 'Secret123!' >/dev/null 2>&1 &&
    grep -q '^smbpasswd -s alice$' "$rl_smb_log" &&
    grep -q '^smbpasswd -a -s alice$' "$rl_smb_log"; then
    test_pass
else
    test_fail "新 SMB 用户时未回退到 smbpasswd -a -s，日志: $(cat "$rl_smb_log")"
fi

test_start "smb_set_password: SMB 命令失败时返回失败且输出不含明文密码"
: >"$rl_smb_log"
RL_SMBPASSWD_MODE=fail
RL_SMBPASSWD_RC=7
rl_output="$(smb_set_password alice 'Secret123!' 2>&1 || true)"
if [[ "$rl_output" != *'Secret123!'* ]] && ! smb_set_password alice 'Secret123!' >/dev/null 2>&1; then
    test_pass
else
    test_fail "SMB 失败时应返回失败且不输出明文密码，输出: $rl_output"
fi
unset RL_SMBPASSWD_RC
RL_SMBPASSWD_MODE=existing

test_start "smb_disable_user: 有 smbpasswd 时调用 smbpasswd -d"
: >"$rl_smb_log"
if smb_disable_user alice >/dev/null 2>&1 && grep -q '^smbpasswd -d alice$' "$rl_smb_log"; then
    test_pass
else
    test_fail "未调用 smbpasswd -d alice"
fi

test_start "smb_disable_user: smbpasswd -d 失败时仍返回成功(用户可能不存在)"
: >"$rl_smb_log"
RL_SMBPASSWD_DISABLE_RC=1
if smb_disable_user alice >/dev/null 2>&1; then
    test_pass
else
    test_fail "smbpasswd -d 失败时应返回成功(用户可能不存在)"
fi
unset RL_SMBPASSWD_DISABLE_RC

test_start "smb_enable_existing_user: 调用 smbpasswd -e"
: >"$rl_smb_log"
if smb_enable_existing_user alice >/dev/null 2>&1 && grep -q '^smbpasswd -e alice$' "$rl_smb_log"; then
    test_pass
else
    test_fail "未调用 smbpasswd -e alice"
fi

test_start "smb_enable_existing_user: smbpasswd -e 失败且用户不存在时返回成功"
: >"$rl_smb_log"
# Override priv_smbpasswd to simulate "Failed to find entry"
priv_smbpasswd() {
    printf 'smbpasswd %s\n' "$*" >>"$rl_smb_log"
    if [[ "$*" == "-e "* ]]; then
        echo "Failed to find entry for user" >&2
        return 1
    fi
    return 0
}
if smb_enable_existing_user alice >/dev/null 2>&1; then
    test_pass
else
    test_fail "smbpasswd -e 失败且用户不存在时应返回成功"
fi

test_start "_smb_sync_password: smb_core 未加载时静默返回0"
# Temporarily undef smb_set_password
unset -f smb_set_password 2>/dev/null || true
if _smb_sync_password alice 'Secret123!' 2>/dev/null; then
    test_pass
else
    test_fail "_smb_sync_password 在 smb_set_password 未定义时应返回0"
fi
# Restore by re-sourcing
source "$PROJECT_ROOT/lib/smb_core.sh"

# --- SMB 管理扩展测试 ---
cat >"$rl_smb_bin_dir/pdbedit" <<'EOS'
#!/bin/bash
printf 'alice:1000:Alice\nbob:1001:Bob\n'
EOS
chmod +x "$rl_smb_bin_dir/pdbedit"

test_start "smb_list_users 列出 SMB 用户"
smb_users="$(smb_list_users)"
if [[ "$smb_users" == *"alice"* && "$smb_users" == *"bob"* ]]; then
    test_pass
else
    test_fail "smb_list_users 输出异常: $smb_users"
fi

test_start "smb_list_users: pdbedit 读取失败时返回 1 并给出错误"
priv_pdbedit() {
    printf 'tdbsam_open: Failed to open/create TDB passdb\n' >&2
    return 1
}
rl_smb_list_fail_out="$(smb_list_users 2>&1)"
rl_smb_list_fail_rc=$?
unset -f priv_pdbedit
if ((rl_smb_list_fail_rc == 1)) && [[ "$rl_smb_list_fail_out" == *"无法读取 SMB 用户列表"* ]]; then
    test_pass
else
    test_fail "读取失败与空用户列表不可区分 (rc=$rl_smb_list_fail_rc): $(printf '%s' "$rl_smb_list_fail_out" | tr '\n' ' ')"
fi

test_start "smb_list_users: pdbedit 成功但无用户时输出为空且 rc=0"
priv_pdbedit() { return 0; }
rl_smb_list_empty_out="$(smb_list_users 2>&1)"
rl_smb_list_empty_rc=$?
unset -f priv_pdbedit
if ((rl_smb_list_empty_rc == 0)) && [[ -z "$rl_smb_list_empty_out" ]]; then
    test_pass
else
    test_fail "空用户列表处理异常 (rc=$rl_smb_list_empty_rc): $(printf '%s' "$rl_smb_list_empty_out" | tr '\n' ' ')"
fi

test_start "smb_list_users: 裸 pdbedit 读取失败同样返回 1"
cat >"$rl_smb_bin_dir/pdbedit" <<'EOS'
#!/bin/bash
printf 'tdbsam_open: Failed to open/create TDB passdb\n' >&2
exit 1
EOS
chmod +x "$rl_smb_bin_dir/pdbedit"
rl_smb_list_bin_out="$(smb_list_users 2>&1)"
rl_smb_list_bin_rc=$?
cat >"$rl_smb_bin_dir/pdbedit" <<'EOS'
#!/bin/bash
printf 'alice:1000:Alice\nbob:1001:Bob\n'
EOS
chmod +x "$rl_smb_bin_dir/pdbedit"
if ((rl_smb_list_bin_rc == 1)) && [[ "$rl_smb_list_bin_out" == *"无法读取 SMB 用户列表"* ]]; then
    test_pass
else
    test_fail "裸 pdbedit 读取失败未上报 (rc=$rl_smb_list_bin_rc)"
fi

test_start "smb_list_users: pdbedit 工具缺失时仍 warn 且返回 0"
# 本机装有真实 /usr/bin/pdbedit，直接移走 stub 仍会被 command -v 命中，
# 因此在子 shell 内用 command 函数桩精确模拟“工具不存在”。
rl_smb_list_missing_out="$(
    command() {
        if [[ "${1:-}" == "-v" && "${2:-}" == "pdbedit" ]]; then
            return 1
        fi
        builtin command "$@"
    }
    smb_list_users
)" 2>&1
rl_smb_list_missing_rc=$?
if ((rl_smb_list_missing_rc == 0)) && [[ "$rl_smb_list_missing_out" == *"pdbedit 不可用"* ]]; then
    test_pass
else
    test_fail "工具缺失时的既有约定被破坏 (rc=$rl_smb_list_missing_rc): $(printf '%s' "$rl_smb_list_missing_out" | tr '\n' ' ')"
fi

test_start "smb_user_exists 检测存在/不存在"
if smb_user_exists alice && ! smb_user_exists charlie; then
    test_pass
else
    test_fail "smb_user_exists 判断错误"
fi

test_start "smb_show_user_status 输出存在状态"
status_output="$(smb_show_user_status alice)"
if [[ "$status_output" == *"存在"* ]]; then
    test_pass
else
    test_fail "smb_show_user_status 输出异常: $status_output"
fi

test_start "smb_show_user_status: 列表读取失败时不得误报为不存在"
priv_pdbedit() { return 1; }
rl_smb_status_fail_out="$(smb_show_user_status alice 2>&1)"
rl_smb_status_fail_rc=$?
unset -f priv_pdbedit
if ((rl_smb_status_fail_rc == 1)) &&
    [[ "$rl_smb_status_fail_out" == *"无法读取"* ]] &&
    [[ "$rl_smb_status_fail_out" != *"账户不存在"* ]]; then
    test_pass
else
    test_fail "读取失败被误报为用户不存在 (rc=$rl_smb_status_fail_rc): $(printf '%s' "$rl_smb_status_fail_out" | tr '\n' ' ')"
fi

test_start "smb_show_user_status 对不存在的用户输出不存在"
status_missing="$(smb_show_user_status charlie)"
if [[ "$status_missing" == *"不存在"* ]]; then
    test_pass
else
    test_fail "smb_show_user_status 不存在用户输出异常: $status_missing"
fi

test_start "smb_delete_user 调用 smbpasswd -x"
: >"$rl_smb_log"
if smb_delete_user alice >/dev/null 2>&1 && grep -q '^smbpasswd -x alice$' "$rl_smb_log"; then
    test_pass
else
    test_fail "未调用 smbpasswd -x alice，日志: $(cat "$rl_smb_log")"
fi

test_start "SMB 用户名非法时拒绝操作"
if ! smb_set_password 'bad;name' 'pw' >/dev/null 2>&1 &&
    ! smb_disable_user '../evil' >/dev/null 2>&1; then
    test_pass
else
    test_fail "非法 SMB 用户名未被拒绝"
fi

# --- SMB 共享目录管理测试 ---
SMB_CONF="$TEST_TMPDIR/smb.conf"
SMB_SHARES_CONF="$TEST_TMPDIR/smb-shares.conf"
cat >"$SMB_CONF" <<'EOF'
[global]
   workgroup = WORKGROUP
[data]
   path = /srv/data
EOF

test_start "smb_share_list 解析 smb.conf 共享"
share_list="$(smb_share_list)"
if [[ "$share_list" == *"data|/srv/data"* ]]; then
    test_pass
else
    test_fail "smb_share_list 输出异常: $share_list"
fi

test_start "smb_share_add 写入 drop-in 配置"
if smb_share_add "team" "/srv/team" "no" && grep -q '^\[team\]' "$SMB_SHARES_CONF" && grep -q 'path = /srv/team' "$SMB_SHARES_CONF"; then
    test_pass
else
    test_fail "smb_share_add 未正确写入共享配置"
fi

test_start "smb_share_remove 删除共享段"
if smb_share_remove "team" && ! grep -q '^\[team\]' "$SMB_SHARES_CONF"; then
    test_pass
else
    test_fail "smb_share_remove 未删除共享段"
fi

test_start "smb_ensure_include 幂等写入主配置 include"
if ! smb_include_status; then
    smb_ensure_include >/dev/null 2>&1
fi
before_count=$(grep -c "include = $SMB_SHARES_CONF" "$SMB_CONF" 2>/dev/null || true)
smb_ensure_include >/dev/null 2>&1
after_count=$(grep -c "include = $SMB_SHARES_CONF" "$SMB_CONF" 2>/dev/null || true)
if smb_include_status && [[ "$before_count" -ge 1 ]] && [[ "$after_count" == "$before_count" ]]; then
    test_pass
else
    test_fail "smb_ensure_include 未幂等写入 include (before=$before_count after=$after_count)"
fi

test_start "smb_share_list 合并 drop-in 配置中的共享"
# 重建干净 drop-in 并新增一个共享，验证 share_list 同时反映主配置与 drop-in
: >"$SMB_SHARES_CONF"
smb_share_add "dropin-share" "/srv/dropin" "yes" >/dev/null 2>&1
share_list="$(smb_share_list)"
if [[ "$share_list" == *"data|/srv/data"* && "$share_list" == *"dropin-share|/srv/dropin"* ]]; then
    test_pass
else
    test_fail "smb_share_list 未合并 drop-in 共享，输出: $share_list"
fi

test_start "smb_share_add 自动写入主配置 include"
# 清掉主配置中的 include 后新增共享，验证会自动补回 include
grep -v "include = $SMB_SHARES_CONF" "$SMB_CONF" >"$SMB_CONF.tmp" && mv "$SMB_CONF.tmp" "$SMB_CONF"
if ! smb_include_status; then
    smb_share_add "auto-include" "/srv/auto" "no" >/dev/null 2>&1
fi
if smb_include_status; then
    test_pass
else
    test_fail "smb_share_add 未自动写入主配置 include（smb.conf 内容: $(cat "$SMB_CONF")）"
fi

test_start "smb_share_add 拒绝可向 drop-in 注入指令的路径（换行）"
# 换行会把 path 之后的内容变成 smb.conf 的新指令行（writable = yes 即为可写共享）
: >"$SMB_SHARES_CONF"
inject_path="/srv/ok
   writable = yes"
if ! smb_share_add "inject" "$inject_path" "no" >/dev/null 2>&1 &&
    ! grep -q 'writable' "$SMB_SHARES_CONF"; then
    test_pass
else
    test_fail "smb_share_add 未拒绝含换行的路径（drop-in: $(cat "$SMB_SHARES_CONF")）"
fi

test_start "smb_share_add 拒绝非绝对路径与 .. 路径段"
: >"$SMB_SHARES_CONF"
if ! smb_share_add "rel" "../../etc" "no" >/dev/null 2>&1 &&
    ! smb_share_add "dotdot" "/srv/../etc" "no" >/dev/null 2>&1 &&
    ! smb_share_add "dotslash" "srv/team" "no" >/dev/null 2>&1 &&
    ! smb_share_add "empty" "" "no" >/dev/null 2>&1; then
    test_pass
else
    test_fail "smb_share_add 未拒绝非绝对路径 / .. 路径段（drop-in: $(cat "$SMB_SHARES_CONF")）"
fi

test_start "smb_share_add 拒绝纯点号 / 纯短横线共享名"
: >"$SMB_SHARES_CONF"
if ! smb_share_add ".." "/srv/x" "no" >/dev/null 2>&1 &&
    ! smb_share_add "." "/srv/x" "no" >/dev/null 2>&1 &&
    ! smb_share_remove ".." >/dev/null 2>&1; then
    test_pass
else
    test_fail "smb_share_add/remove 未拒绝 '..' / '.'（drop-in: $(cat "$SMB_SHARES_CONF")）"
fi

test_start "共享名按字面量匹配：删除 a.b 不得误删 axb"
# 回归缺陷：共享名曾被直接拼进 grep/awk 正则，`.` 是通配符，
# `smb_share_remove a.b` 会连带删除 [axb] 段（root 拥有的配置被误改）。
: >"$SMB_SHARES_CONF"
smb_share_add "a.b" "/srv/ab" "no" >/dev/null 2>&1
smb_share_add "axb" "/srv/axb" "no" >/dev/null 2>&1
smb_share_remove "a.b" >/dev/null 2>&1
if grep -q '^\[axb\]' "$SMB_SHARES_CONF" && ! grep -q '^\[a\.b\]' "$SMB_SHARES_CONF"; then
    test_pass
else
    test_fail "共享名被当作正则匹配导致误删（drop-in: $(cat "$SMB_SHARES_CONF")）"
fi

PATH="$old_path"
cleanup_test_env
test_suite_end
