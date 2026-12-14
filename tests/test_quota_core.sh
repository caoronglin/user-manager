#!/bin/bash
# test_quota_core.sh - quota_core 组配额测试

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

source "$SCRIPT_DIR/test_framework.sh"

setup_test_env

source "$PROJECT_ROOT/lib/common.sh"
source "$PROJECT_ROOT/lib/config.sh"
source "$PROJECT_ROOT/lib/quota_core.sh"

rl_setquota_log="$TEST_TMPDIR/setquota.log"

rl_priv_setquota() {
    printf '%s\n' "$*" >>"$rl_setquota_log"
}

priv_setquota() {
    printf '%s\n' "$*" >>"$rl_setquota_log"
}

rl_priv_repquota() {
    if [[ "${1:-}" == "-g" && "${2:-}" == "/home" ]]; then
        cat <<'EOF'
*** Report for group quotas on /home
Block grace time: 7days; Inode grace time: 7days
                        Block limits                File limits
Group           used    soft    hard  grace    used  soft  hard  grace
----------------------------------------------------------------------
testgroup --    1024    2048    2048              0     0     0
other     --       0       0       0              0     0     0
EOF
        return 0
    fi
    return 1
}

setquota() { return 0; }
repquota() { rl_priv_repquota "$@"; }
mountpoint() { return 0; }
id() { [[ "${1:-}" == "alice" ]]; }
get_user_email() { [[ "${1:-}" == "alice" ]] && printf 'alice@example.com\n'; }
send_quota_hard_limit_email() {
    printf 'quota-mail %s|%s|%s|%s\n' "$1" "$2" "$3" "${4:-}" >>"$rl_setquota_log"
    [[ "${RL_QUOTA_MAIL_FAIL:-0}" != "1" ]]
}

test_suite_start "Quota Core group mode"

test_start "set_user_quota: 用户配额使用向上取整 KB 且 soft=hard"
: >"$rl_setquota_log"
if set_user_quota alice 1073741825 /home >/dev/null 2>&1 &&
    grep -q '^-u alice 1048577 1048577 0 0 /home$' "$rl_setquota_log"; then
    test_pass
else
    test_fail "用户配额未按字节向上取整为 KB 或 soft/hard 不一致"
fi

test_start "set_user_quota: 0 字节配额无效"
: >"$rl_setquota_log"
if ! set_user_quota alice 0 /home >/dev/null 2>&1 && [[ ! -s "$rl_setquota_log" ]]; then
    test_pass
else
    test_fail "0 字节配额应被拒绝且不调用 setquota"
fi

test_start "set_user_quota: 设置成功后发送硬配额通知且通知失败不阻断"
: >"$rl_setquota_log"
if set_user_quota alice 1073741824 /home >/dev/null 2>&1 &&
    grep -q '^quota-mail alice|alice@example.com|1.0 GB|' "$rl_setquota_log"; then
    RL_QUOTA_MAIL_FAIL=1
    set_user_quota alice 1073741824 /home >/dev/null 2>&1
    mail_fail_rc=$?
    unset RL_QUOTA_MAIL_FAIL
    if [[ "$mail_fail_rc" == "0" ]]; then
        test_pass
    else
        test_fail "通知失败不应阻断配额设置成功"
    fi
else
    test_fail "配额设置成功后未触发硬配额通知"
fi

test_start "rl_quota_set_group: 输入字节时按 KB 设置软/硬配额"
: >"$rl_setquota_log"
if rl_quota_set_group testgroup 1073741824 /home >/dev/null 2>&1 &&
    [[ "$(cat "$rl_setquota_log" 2>/dev/null)" == "-g testgroup 1048576 1048576 0 0 /home" ]]; then
    test_pass
else
    test_fail "未将字节正确转换为 KB 或未正确设置软/硬配额"
fi

test_start "rl_quota_get_group: 查询并筛选组配额行"
rl_group_quota="$(rl_quota_get_group testgroup /home 2>/dev/null || true)"
if [[ "$rl_group_quota" == testgroup\ --* ]]; then
    test_pass
else
    test_fail "未返回 testgroup 配额行: $rl_group_quota"
fi

test_start "rl_quota_set_group: 缺少参数时失败"
if ! rl_quota_set_group "" 4096 /home >/dev/null 2>&1; then
    test_pass
else
    test_fail "缺少组名时应失败"
fi

test_start "rl_quota_set_group: 非数字配额时失败"
if ! rl_quota_set_group testgroup "1G" /home >/dev/null 2>&1; then
    test_pass
else
    test_fail "非数字配额时应失败"
fi

test_start "rl_quota_get_group: 缺少组名时失败"
if ! rl_quota_get_group "" /home >/dev/null 2>&1; then
    test_pass
else
    test_fail "缺少组名时应失败"
fi

test_start "show_disk_usage_warnings: 非 TTY 输出纯文本且不重复百分比"
old_all_disks=("${ALL_DISKS[@]}")
old_data_base="$DATA_BASE"
old_threshold="$DISK_WARNING_THRESHOLD"
ALL_DISKS=(5)
DATA_BASE="$TEST_TMPDIR/mnt"
DISK_WARNING_THRESHOLD=90
mkdir -p "$DATA_BASE/data05"
mountpoint() {
    local p="${2:-$1}"
    [[ "$p" == "$DATA_BASE/data05" ]]
}
df() {
    printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n'
    printf '/dev/mock 1000 960 40 96%% %s\n' "$DATA_BASE/data05"
}
warning_output="$(show_disk_usage_warnings 2>&1)"
warning_pct_count=$(printf '%s\n' "$warning_output" | grep -o '96%' | wc -l | tr -d ' ')
if [[ "$warning_output" == *"WARNING data05 96% > 90%"* ]] &&
    [[ "$warning_output" != *$'\033'* ]] &&
    [[ "$warning_pct_count" == "1" ]]; then
    test_pass
else
    test_fail "非 TTY 告警应为纯文本且只出现一次 96%，输出: $warning_output"
fi

test_start "show_disk_usage_warnings: 强制 TTY 输出不重复百分比"
USER_MANAGER_FORCE_TTY=1
tty_warning_output="$(show_disk_usage_warnings 2>&1)"
unset USER_MANAGER_FORCE_TTY
tty_pct_count=$(printf '%s\n' "$tty_warning_output" | grep -o '96%' | wc -l | tr -d ' ')
if [[ "$tty_pct_count" == "1" ]] && [[ "$tty_warning_output" == *"> 90%"* ]]; then
    test_pass
else
    test_fail "TTY 告警不应重复 96%，输出: $tty_warning_output"
fi
ALL_DISKS=("${old_all_disks[@]}")
DATA_BASE="$old_data_base"
DISK_WARNING_THRESHOLD="$old_threshold"
unset -f mountpoint df

# Ubuntu 26.04: 本地化 repquota 标题、tmpfs 警告与 ext4 内置配额。
priv_quota() { return 1; }
priv_repquota() {
    case "${1:-}:${2:-}" in
    -u:/mnt/data06)
        cat <<'EOF'
*** user 配额的报告清单 基于设备 /dev/sdf
块超额时限：7天；节点超额时限：7天
                        Block limits                File limits
用户    已用 软限额 硬限额 超额时限 已用 软限额 硬限额 超额时限
----------------------------------------------------------------------
alice     --     42      0      2048          2   0 0
root      --     20      0         0          2   0 0
EOF
        [[ "${RL_TEST_QUOTA_WARN:-0}" == 1 ]] && return 2
        return 0
        ;;
    -g:/mnt/data06)
        printf 'Group -- used soft hard\nroot -- 20 0 0\n'
        return 0
        ;;
    esac
    return 1
}
findmnt() {
    [[ " $* " == *" /mnt/data06 "* ]] && {
        if [[ " $* " == *" SOURCE,FSTYPE,OPTIONS "* ]]; then
            printf '/dev/sdf ext4 rw,usrquota,grpquota\n'
        else
            printf '/dev/sdf\n'
        fi
        return 0
    }
    return 1
}
mountpoint() {
    [[ "${2:-${1:-}}" == "/mnt/data06" ]]
}
test_start "配额：中文 repquota 报告正常解析并保留硬限额"
quota_out="$(get_user_quota_info alice /mnt/data06 2>/dev/null || true)"
assert_equals "43008:2097152" "$quota_out" "应从中文报告读取已用 42 KiB 与硬限额 2048 KiB"

test_start "配额：tmpfs 警告导致工具非零但目标报告完整时仍能读取"
RL_TEST_QUOTA_WARN=1
quota_warn_out="$(get_user_quota_info alice /mnt/data06 2>/dev/null || true)"
unset RL_TEST_QUOTA_WARN
assert_equals "43008:2097152" "$quota_warn_out" "目标用户完整数据不能因无关 tmpfs 警告丢失"

test_start "配额：只识别真正的数据行，不把本地化标题当成用户名"
quota_users="$(collect_quota_users /mnt/data06 2>/dev/null)"
if [[ "$quota_users" == *alice* ]] && [[ "$quota_users" == *root* ]] &&
    [[ "$quota_users" != *"用户"* ]]; then
    test_pass
else
    test_fail "未正确过滤配额数据行: $quota_users"
fi

test_start "配额健康检查：只读报告，不调用 quotaon 或修改挂载"
health="$(quota_mount_health /mnt/data06 2>/dev/null)"
if [[ "$health" == *"filesystem=ext4"* ]] &&
    [[ "$health" == *"user_report=readable"* ]] &&
    [[ "$health" == *"group_report=readable"* ]]; then
    test_pass
else
    test_fail "健康报告错误: $health"
fi

test_start "配额健康检查：报告失败不能误报已启用"
if ! quota_mount_health /mnt/data07 >/dev/null 2>&1; then
    test_pass
else
    test_fail "未挂载的文件系统应返回非零"
fi

# ---------------------------------------------------------------------------
# 生产环境 IFS 回归
# 所有 CLI 入口脚本（run.sh / user_manager.sh / scripts/rl-*.sh）统一设置
# IFS=$'\n\t'（不含空格）。库函数里任何“按空白分隔字段”的裸 read 都会因此
# 把整行塞进第一个变量。以下用例在子 shell 中模拟该生产环境。
#
# 注意：桩函数同样不能依赖 IFS。此处重装的 findmnt 桩用 ${!#} 取末位参数，
# 因为 "$*" 在 IFS=$'\n\t' 下以换行拼接，会让上游按空格构造的匹配模式全部落空。
# ---------------------------------------------------------------------------
quota_test_stub_findmnt() {
    findmnt() {
        case "${!#}" in
        SOURCE,FSTYPE,OPTIONS) printf '/dev/sdf ext4 rw,usrquota,grpquota\n' ;;
        SOURCE) printf '/dev/sdf\n' ;;
        *) return 1 ;;
        esac
    }
}

test_start "配额：生产 IFS(\$'\\n\\t') 下 get_user_quota_info 仍返回正确字节"
bad_ifs_quota="$(
    IFS=$'\n\t'
    quota_test_stub_findmnt
    get_user_quota_info alice /mnt/data06 2>/dev/null
)"
assert_equals "43008:2097152" "$bad_ifs_quota" "生产 IFS 下配额不能退化为 0:0"

test_start "配额健康检查：生产 IFS(\$'\\n\\t') 下可读报告应判定成功"
bad_ifs_health_rc=0
bad_ifs_health="$(
    IFS=$'\n\t'
    quota_test_stub_findmnt
    quota_mount_health /mnt/data06 2>/dev/null
)" || bad_ifs_health_rc=$?
if [[ "$bad_ifs_health_rc" -eq 0 ]] &&
    [[ "$bad_ifs_health" == *"filesystem=ext4"* ]] &&
    [[ "$bad_ifs_health" == *"user_report=readable"* ]]; then
    test_pass
else
    test_fail "生产 IFS 下健康检查应返回 0 且含 filesystem=/user_report=，rc=$bad_ifs_health_rc 输出: $bad_ifs_health"
fi

test_start "磁盘概览：生产 IFS(\$'\\n\\t') 下 df 字段仍能正确拆分"
bad_ifs_overview_rc=0
bad_ifs_overview="$(
    IFS=$'\n\t'
    ALL_DISKS=(5)
    DATA_BASE="$TEST_TMPDIR/mnt"
    mountpoint() {
        local p="${2:-$1}"
        [[ "$p" == "$DATA_BASE/data05" ]]
    }
    df() {
        printf 'Filesystem 1B-blocks Used Available Use%% Mounted on\n'
        printf '/dev/mock 2147483648 1073741824 1073741824 50%% %s\n' "$DATA_BASE/data05"
    }
    show_disk_overview
)" || bad_ifs_overview_rc=$?
# 2147483648 B = 2.0 GB，1073741824 B = 1.0 GB（total/used/avail）
if [[ "$bad_ifs_overview_rc" -eq 0 ]] &&
    [[ "$bad_ifs_overview" == *"2.0 GB"* ]] &&
    [[ "$bad_ifs_overview" == *"1.0 GB"* ]] &&
    [[ "$bad_ifs_overview" == *"data05"* ]]; then
    test_pass
else
    test_fail "生产 IFS 下 df 概览应显示 2.0 GB / 1.0 GB，rc=$bad_ifs_overview_rc 输出: $bad_ifs_overview"
fi


test_start "安全审计：rl_quota_get_group/set_group 拒绝正则与参数注入"
if ! rl_quota_get_group "^root.*" /mnt/data06 >/dev/null 2>&1 &&
    ! rl_quota_get_group "-a" /mnt/data06 >/dev/null 2>&1 &&
    ! rl_quota_set_group "bad;grp" 1024 /mnt/data06 >/dev/null 2>&1; then
    test_pass
else
    test_fail "组配额未拦截非法组名或正则注入"
fi

test_start "配额解析：支持长设备路径换行折行的 quota -u 两行输出"
priv_quota() {
    cat <<'QEOF'
Disk quotas for user alice (uid 1001):
     Filesystem  blocks   quota   limit   grace   files   quota   limit   grace
/dev/mapper/ubuntu--vg-data06
                     64       0    4096               3       0       0
QEOF
    return 0
}
wrapped_quota="$(
    quota() { return 0; }
    findmnt() { printf '/dev/mapper/ubuntu--vg-data06\n'; }
    get_user_quota_info alice /mnt/data06 2>/dev/null || true
)"
priv_quota() { return 1; }
assert_equals "65536:4194304" "$wrapped_quota" "折行 quota 输出应解析出 64 KiB 与 4096 KiB"

unset -f priv_quota priv_repquota findmnt

cleanup_test_env
test_suite_end
