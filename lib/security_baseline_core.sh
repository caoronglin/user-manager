#!/bin/bash
# security_baseline_core.sh - SSH 与 fail2ban 安全基线核心模块

: "${SECURITY_BASELINE_ETC_DIR:=/etc}"
: "${SECURITY_BASELINE_SSH_CONFIG:=$SECURITY_BASELINE_ETC_DIR/ssh/sshd_config}"
: "${SECURITY_BASELINE_SSHD_DROPIN_DIR:=$SECURITY_BASELINE_ETC_DIR/ssh/sshd_config.d}"
: "${SECURITY_BASELINE_SSH_BANNER_FILE:=$SECURITY_BASELINE_ETC_DIR/ssh/user-manager-banner}"
: "${SECURITY_BASELINE_FAIL2BAN_JAIL_DIR:=$SECURITY_BASELINE_ETC_DIR/fail2ban/jail.d}"
: "${SECURITY_BASELINE_PAM_HOOK_FILE:=$SECURITY_BASELINE_ETC_DIR/pam.d/user-manager-ssh-guard}"
: "${SECURITY_BASELINE_SSH_GUARD_STATE_DIR:=${DATA_DIR:-/tmp/user-manager}/ssh_guard}"
: "${SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES:=3}"
: "${SECURITY_BASELINE_SSH_GUARD_WINDOW_SECONDS:=300}"
: "${SECURITY_BASELINE_SSH_GUARD_BAN_SECONDS:=300}"
: "${SECURITY_BASELINE_SSH_GUARD_MSG:=已失败3次，该IP将被封禁5分钟}"
: "${SECURITY_BASELINE_SYSTEMCTL_BIN:=systemctl}"
: "${SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN:=fail2ban-client}"
: "${SECURITY_BASELINE_JOURNALCTL_BIN:=journalctl}"
: "${SECURITY_BASELINE_SSHD_BIN:=sshd}"
: "${SECURITY_BASELINE_AUTH_LOG:=/var/log/auth.log}"

_security_baseline_msg_info() {
    if declare -F msg_info >/dev/null 2>&1; then
        msg_info "$*"
    else
        printf '%s\n' "$*"
    fi
}

_security_baseline_msg_warn() {
    if declare -F msg_warn >/dev/null 2>&1; then
        msg_warn "$*"
    else
        printf 'WARN: %s\n' "$*" >&2
    fi
}

_security_baseline_msg_err() {
    if declare -F msg_err >/dev/null 2>&1; then
        msg_err "$*"
    else
        printf 'ERROR: %s\n' "$*" >&2
    fi
}

_security_baseline_run_command() {
    if [[ $# -eq 0 ]]; then
        return 1
    fi

    if declare -F run_privileged >/dev/null 2>&1; then
        run_privileged "$@"
    else
        "$@"
    fi
}

_security_baseline_systemctl() {
    if declare -F priv_systemctl >/dev/null 2>&1; then
        priv_systemctl "$@"
    else
        _security_baseline_run_command "$SECURITY_BASELINE_SYSTEMCTL_BIN" "$@"
    fi
}

_security_baseline_require_fail2ban_client() {
    if command -v "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" >/dev/null 2>&1; then
        return 0
    fi

    _security_baseline_msg_err "未找到 fail2ban-client，请先安装 fail2ban"
    return 1
}

_security_baseline_fail2ban_client() {
    _security_baseline_require_fail2ban_client || return 1
    _security_baseline_run_command "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" "$@"
}

_security_baseline_write_fail2ban_jail_file() {
    local jail_file="$1"
    shift

    if [[ $# -eq 0 ]]; then
        return 1
    fi

    if declare -F write_privileged_text_file >/dev/null 2>&1; then
        printf '%s\n' "$@" | write_privileged_text_file "$jail_file" "0644" "root:root" || return 1
    else
        printf '%s\n' "$@" >"$jail_file" || return 1
    fi
}

_security_baseline_enable_restart_fail2ban() {
    _security_baseline_systemctl enable fail2ban || return 1
    _security_baseline_systemctl restart fail2ban || return 1
}

_security_baseline_read_effective_lines() {
    local main_file="$SECURITY_BASELINE_SSH_CONFIG"
    local dropin_dir="$SECURITY_BASELINE_SSHD_DROPIN_DIR"
    local file

    if [[ -f "$main_file" ]]; then
        printf '%s\n' "$main_file"
    fi

    if [[ -d "$dropin_dir" ]]; then
        while IFS= read -r file; do
            printf '%s\n' "$file"
        done < <(printf '%s\n' "$dropin_dir"/*.conf 2>/dev/null | sort)
    fi
}

_security_baseline_extract_keyword_from_file() {
    local file="$1"
    local keyword="$2"

    awk -v key="$keyword" '
        /^[[:space:]]*#/ { next }
        {
            line=$0
            sub(/[[:space:]]+#.*$/, "", line)
            if (match(line, "^[[:space:]]*" key "[[:space:]]+")) {
                value=substr(line, RLENGTH + 1)
                sub(/^[[:space:]]+/, "", value)
                sub(/[[:space:]]+$/, "", value)
                if (value != "") {
                    found=value
                }
            }
        }
        END {
            if (found != "") {
                print found
            }
        }
    ' "$file"
}

security_baseline_get_sshd_effective_value() {
    local keyword="$1"
    local file
    local value=""

    if [[ -z "$keyword" ]]; then
        _security_baseline_msg_err "未指定 sshd 配置关键项"
        return 1
    fi

    while IFS= read -r file; do
        [[ -f "$file" ]] || continue
        local candidate
        candidate="$(_security_baseline_extract_keyword_from_file "$file" "$keyword")"
        if [[ -n "$candidate" ]]; then
            value="$candidate"
        fi
    done < <(_security_baseline_read_effective_lines)

    if [[ -n "$value" ]]; then
        printf '%s\n' "$value"
        return 0
    fi

    return 1
}

security_baseline_collect_sshd_settings() {
    local permit_root password_auth pubkey_auth

    permit_root="$(security_baseline_get_sshd_effective_value PermitRootLogin 2>/dev/null || true)"
    password_auth="$(security_baseline_get_sshd_effective_value PasswordAuthentication 2>/dev/null || true)"
    pubkey_auth="$(security_baseline_get_sshd_effective_value PubkeyAuthentication 2>/dev/null || true)"

    printf 'PermitRootLogin=%s\n' "${permit_root:-<unset>}"
    printf 'PasswordAuthentication=%s\n' "${password_auth:-<unset>}"
    printf 'PubkeyAuthentication=%s\n' "${pubkey_auth:-<unset>}"
}

security_baseline_sshd_summary() {
    local config_source="file-parse"

    if command -v "$SECURITY_BASELINE_SSHD_BIN" >/dev/null 2>&1; then
        if "$SECURITY_BASELINE_SSHD_BIN" -T >/dev/null 2>&1; then
            config_source="sshd -T available, showing parsed file result"
        fi
    fi

    printf 'source=%s\n' "$config_source"
    security_baseline_collect_sshd_settings
}

security_baseline_show_recent_auth_failures() {
    local lines="${1:-20}"
    local pattern='Failed password|authentication failure|Invalid user|maximum authentication attempts exceeded|Connection closed by authenticating user'

    if command -v "$SECURITY_BASELINE_JOURNALCTL_BIN" >/dev/null 2>&1; then
        local output=""
        output="$({ "$SECURITY_BASELINE_JOURNALCTL_BIN" -u ssh -u sshd -n "$lines" --no-pager 2>/dev/null || true; } | grep -E "$pattern" || true)"
        if [[ -n "$output" ]]; then
            printf '%s\n' "$output"
            return 0
        fi
    fi

    if [[ -f "$SECURITY_BASELINE_AUTH_LOG" ]]; then
        grep -E "$pattern" "$SECURITY_BASELINE_AUTH_LOG" 2>/dev/null | tail -n "$lines"
        return 0
    fi

    _security_baseline_msg_warn "未找到认证失败日志来源"
    return 1
}

security_baseline_fail2ban_readonly() {
    local mode="${1:-all}" summary jails jail report failed=0
    _security_baseline_require_fail2ban_client || return 1
    # Intentionally no sudo/run_privileged here. Root may use the same query,
    # ordinary HPC users only see what the daemon/socket already grants.
    if ! summary=$("$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" status 2>&1); then
        printf 'Fail2ban 状态不可用（服务、socket 或访问权限）: %s\n' "$summary" >&2
        return 1
    fi
    if [[ "$mode" == all ]]; then
        printf '%s\n' "$summary"
        jails=$(awk -F'Jail list:' '/Jail list:/ {gsub(/[[:space:]]/, "", $2); gsub(/,/, "\n", $2); print $2}' <<<"$summary")
    else
        jails="$mode"
    fi
    while IFS= read -r jail; do
        [[ -n "$jail" ]] || continue
        if [[ ! "$jail" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
            printf '无法识别 jail 名称\n' >&2
            failed=1
            continue
        fi
        if report=$("$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" status "$jail" 2>&1); then
            printf '\n=== jail: %s ===\n%s\n' "$jail" "$report"
        else
            printf '\n=== jail: %s ===\n状态不可读: %s\n' "$jail" "$report" >&2
            failed=1
        fi
    done <<<"$jails"
    return "$failed"
}

security_baseline_show_fail2ban_status() {
    local service_enabled="unknown"
    local service_active="unknown"

    _security_baseline_require_fail2ban_client || return 1

    if command -v "$SECURITY_BASELINE_SYSTEMCTL_BIN" >/dev/null 2>&1; then
        service_enabled="$($SECURITY_BASELINE_SYSTEMCTL_BIN is-enabled fail2ban 2>/dev/null || true)"
        service_active="$($SECURITY_BASELINE_SYSTEMCTL_BIN is-active fail2ban 2>/dev/null || true)"
    fi

    printf 'fail2ban enabled: %s\n' "${service_enabled:-unknown}"
    printf 'fail2ban active: %s\n' "${service_active:-unknown}"
    _security_baseline_fail2ban_client status
    echo ""
    _security_baseline_fail2ban_client status sshd
}

security_baseline_fail2ban_list_jails() {
    local status_output

    status_output="$(_security_baseline_fail2ban_client status)" || return 1

    awk -F'Jail list:' '
        /Jail list:/ {
            gsub(/^[[:space:]]+/, "", $2)
            gsub(/[[:space:]]+$/, "", $2)
            n=split($2, items, /,[[:space:]]*/)
            for (i=1; i<=n; i++) {
                if (items[i] != "") {
                    print items[i]
                }
            }
        }
    ' <<<"$status_output"
}

security_baseline_fail2ban_show_jail_status() {
    local jail_name="$1"

    if [[ -z "$jail_name" ]]; then
        _security_baseline_msg_err "未指定 fail2ban jail 名称"
        return 1
    fi

    _security_baseline_fail2ban_client status "$jail_name"
}

security_baseline_fail2ban_show_sshd_status() {
    security_baseline_fail2ban_show_jail_status sshd
}

security_baseline_write_fail2ban_sshd_jail() {
    local bantime_seconds="${1:-300}"
    local findtime_seconds="${2:-300}"
    local maxretry="${3:-3}"
    local jail_dir="$SECURITY_BASELINE_FAIL2BAN_JAIL_DIR"
    local jail_file="$jail_dir/sshd.local"

    if [[ ! "$bantime_seconds" =~ ^[0-9]+$ ]] || [[ ! "$findtime_seconds" =~ ^[0-9]+$ ]]; then
        _security_baseline_msg_err "bantime 与 findtime 需要是纯秒数"
        return 1
    fi

    if [[ "$maxretry" =~ ^[0-9]+m$ ]]; then
        maxretry="${maxretry%m}"
    fi

    if [[ ! "$maxretry" =~ ^[0-9]+$ ]]; then
        _security_baseline_msg_err "maxretry 需要是整数"
        return 1
    fi

    if declare -F priv_mkdir >/dev/null 2>&1; then
        priv_mkdir -p "$jail_dir" || return 1
    else
        mkdir -p "$jail_dir" || return 1
    fi

    _security_baseline_write_fail2ban_jail_file "$jail_file" \
        '[sshd]' \
        'enabled = true' \
        'backend = systemd' \
        'port = ssh' \
        'logpath = %(sshd_log)s' \
        "maxretry = $maxretry" \
        "findtime = $findtime_seconds" \
        "bantime = $bantime_seconds" || return 1

    printf '%s\n' "$jail_file"
}

security_baseline_configure_fail2ban_sshd_jail() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk ssh.fail2ban.policy unit "sshd" unknown _risk_impl_security_baseline_configure_fail2ban_sshd_jail "$@"
    else
        _risk_impl_security_baseline_configure_fail2ban_sshd_jail "$@"
    fi
}

_risk_impl_security_baseline_configure_fail2ban_sshd_jail() {
    local bantime_seconds="${1:-300}"
    local findtime_seconds="${2:-300}"
    local maxretry="${3:-3}"

    security_baseline_write_fail2ban_sshd_jail "$bantime_seconds" "$findtime_seconds" "$maxretry" >/dev/null || return 1

    _security_baseline_enable_restart_fail2ban || return 1

    return 0
}

# ============================================================
# SSH 登录前安全警告 (Banner) 与 3 次失败封禁 5 分钟守卫
# ============================================================

_security_baseline_write_text() {
    local target_file="$1"
    shift
    local dir
    dir=$(dirname "$target_file")
    if declare -F priv_mkdir >/dev/null 2>&1; then
        priv_mkdir -p "$dir" || return 1
    else
        mkdir -p "$dir" || return 1
    fi

    if declare -F write_privileged_text_file >/dev/null 2>&1 && [[ ! -w "$dir" ]]; then
        printf '%s\n' "$@" | write_privileged_text_file "$target_file" "0644" "root:root"
    else
        printf '%s\n' "$@" >"$target_file"
    fi
}

security_baseline_write_ssh_banner() {
    local banner_file="${1:-$SECURITY_BASELINE_SSH_BANNER_FILE}"
    local dropin_file="$SECURITY_BASELINE_SSHD_DROPIN_DIR/90-user-manager-banner.conf"

    if [[ ! "$banner_file" =~ ^/[a-zA-Z0-9_./-]+$ || "$banner_file" == *".."* ]]; then
        _security_baseline_msg_err "无效的 SSH Banner 路径: $banner_file"
        return 1
    fi

    _security_baseline_write_text "$banner_file" \
        '====================================================================' \
        '[SSH 安全登录前警告 / SSH PRE-LOGIN SECURITY WARNING]' \
        '本主机已启用 SSH 密码错误防爆破策略：' \
        '  - 同一 IP 在 5 分钟内连续认证失败 3 次，将被封禁 5 分钟。' \
        '  - 触发封禁后将返回提示：已失败3次，该IP将被封禁5分钟' \
        '  - 所有登录尝试与源 IP 均受安全审计与 Fail2ban 监控。' \
        '====================================================================' || return 1

    _security_baseline_write_text "$dropin_file" \
        '# Managed by user-manager: SSH pre-login warning and retry cap' \
        "Banner $banner_file" \
        'MaxAuthTries 3' \
        'LoginGraceTime 60' || return 1

    printf '%s\n' "$banner_file"
    printf '%s\n' "$dropin_file"
}

# shellcheck disable=SC2120
security_baseline_configure_ssh_banner() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk ssh.banner host "sshd" unknown _risk_impl_security_baseline_configure_ssh_banner "$@"
    else
        _risk_impl_security_baseline_configure_ssh_banner "$@"
    fi
}

_risk_impl_security_baseline_configure_ssh_banner() {
    local banner_file="${1:-$SECURITY_BASELINE_SSH_BANNER_FILE}"
    security_baseline_write_ssh_banner "$banner_file" >/dev/null || return 1

    if command -v "$SECURITY_BASELINE_SSHD_BIN" >/dev/null 2>&1; then
        "$SECURITY_BASELINE_SSHD_BIN" -t >/dev/null 2>&1 || {
            _security_baseline_msg_err "sshd 配置校验失败，请检查 Banner drop-in"
            return 1
        }
    fi

    if command -v "$SECURITY_BASELINE_SYSTEMCTL_BIN" >/dev/null 2>&1; then
        if "$SECURITY_BASELINE_SYSTEMCTL_BIN" is-active ssh >/dev/null 2>&1; then
            _security_baseline_systemctl reload ssh || true
        elif "$SECURITY_BASELINE_SYSTEMCTL_BIN" is-active sshd >/dev/null 2>&1; then
            _security_baseline_systemctl reload sshd || true
        fi
    fi

    _security_baseline_msg_info "已启用 SSH 登录前安全提示 Banner: $banner_file"
    return 0
}

_security_baseline_ssh_guard_sanitize_ip() {
    local ip="${1:-}"
    [[ -n "$ip" ]] || return 1
    # 严格校验 IPv4 或 IPv6，拒绝单点 '.'、前导/尾随点、% 或路径遍历形态
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local o1 o2 o3 o4
        IFS='.' read -r o1 o2 o3 o4 <<<"$ip"
        if ((10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255)); then
            printf '%s' "$ip"
            return 0
        fi
        return 1
    fi
    if [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" != *":::"* ]]; then
        printf '%s' "${ip//:/_}"
        return 0
    fi
    return 1
}

_security_baseline_ssh_guard_now() {
    local explicit_now="${1:-}"
    if [[ "$explicit_now" =~ ^[0-9]+$ ]]; then
        printf '%s' "$explicit_now"
    else
        date +%s
    fi
}

_security_baseline_ssh_guard_ban_ip() {
    local ip="$1"
    if [[ "${SECURITY_BASELINE_SSH_GUARD_DRY_RUN:-0}" != "1" ]]; then
        if command -v "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" >/dev/null 2>&1; then
            "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" set sshd banip "$ip" >/dev/null 2>&1 || true
        fi
    fi
    if declare -F acl_audit_log >/dev/null 2>&1; then
        acl_audit_log "SSH_IP_BANNED" "$ip" "DENIED" "$SECURITY_BASELINE_SSH_GUARD_MSG"
    fi
}

_security_baseline_ssh_guard_read_state() {
    local state_file="$1"
    local now="$2"
    local window="$3"
    local out_banned_until=0
    local -a out_fails=()

    if [[ -f "$state_file" ]]; then
        local line ts
        while IFS= read -r line; do
            case "$line" in
            banned_until=*)
                ts="${line#banned_until=}"
                [[ "$ts" =~ ^[0-9]+$ ]] && out_banned_until="$ts"
                ;;
            fail=*)
                ts="${line#fail=}"
                if [[ "$ts" =~ ^[0-9]+$ ]] && ((now - ts <= window)); then
                    out_fails+=("$ts")
                fi
                ;;
            esac
        done <"$state_file"
    fi

    printf '%s\n' "$out_banned_until"
    if ((${#out_fails[@]} > 0)); then
        printf '%s\n' "${out_fails[@]}"
    fi
}

_security_baseline_ssh_guard_write_state() {
    local state_file="$1"
    local banned_until="$2"
    shift 2
    if [[ -L "$state_file" ]]; then
        _security_baseline_msg_err "拒绝写入符号链接状态文件: $state_file"
        return 1
    fi
    local tmp_file
    tmp_file=$(mktemp "${state_file}.tmp.XXXXXX") || return 1
    chmod 600 "$tmp_file" 2>/dev/null || true
    {
        printf 'banned_until=%s\n' "$banned_until"
        local ts
        for ts in "$@"; do
            [[ -n "$ts" ]] && printf 'fail=%s\n' "$ts"
        done
    } >"$tmp_file"
    mv -f -- "$tmp_file" "$state_file"
}

security_baseline_ssh_guard_check_ip() {
    local ip="${1:-}"
    local now
    now=$(_security_baseline_ssh_guard_now "${2:-}")
    local safe_ip state_dir state_file
    safe_ip=$(_security_baseline_ssh_guard_sanitize_ip "$ip") || {
        _security_baseline_msg_err "无效的源 IP: $ip"
        return 2
    }

    state_dir="$SECURITY_BASELINE_SSH_GUARD_STATE_DIR"
    state_file="$state_dir/${safe_ip}.state"
    [[ -f "$state_file" ]] || {
        printf 'allowed ip=%s failures=0/%s\n' "$ip" "$SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES"
        return 0
    }

    local -a parsed=()
    mapfile -t parsed < <(_security_baseline_ssh_guard_read_state "$state_file" "$now" "$SECURITY_BASELINE_SSH_GUARD_WINDOW_SECONDS")
    local banned_until="${parsed[0]:-0}"
    local fail_count=$((${#parsed[@]} - 1))

    if ((banned_until > now)); then
        printf '%s\n' "$SECURITY_BASELINE_SSH_GUARD_MSG" >&2
        return 1
    fi

    printf 'allowed ip=%s failures=%d/%s\n' "$ip" "$fail_count" "$SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES"
    return 0
}

security_baseline_ssh_guard_record_failure() {
    local ip="${1:-}"
    local now
    now=$(_security_baseline_ssh_guard_now "${2:-}")
    local max_failures="${SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES:-3}"
    local window_seconds="${SECURITY_BASELINE_SSH_GUARD_WINDOW_SECONDS:-300}"
    local ban_seconds="${SECURITY_BASELINE_SSH_GUARD_BAN_SECONDS:-300}"

    local safe_ip
    safe_ip=$(_security_baseline_ssh_guard_sanitize_ip "$ip") || {
        _security_baseline_msg_err "无效的源 IP: $ip"
        return 2
    }

    local state_dir="$SECURITY_BASELINE_SSH_GUARD_STATE_DIR"
    mkdir -p "$state_dir" && chmod 700 "$state_dir" || return 1
    local state_file="$state_dir/${safe_ip}.state"
    local lock_file="$state_dir/.guard.lock"

    _ssh_guard_update() {
        local -a parsed=()
        mapfile -t parsed < <(_security_baseline_ssh_guard_read_state "$state_file" "$now" "$window_seconds")
        local banned_until="${parsed[0]:-0}"
        local -a fails=()
        local i
        for ((i = 1; i < ${#parsed[@]}; i++)); do
            fails+=("${parsed[$i]}")
        done

        # 若仍处于 5 分钟封禁期，直接拒绝并返回精确提示
        if ((banned_until > now)); then
            printf '%s\n' "$SECURITY_BASELINE_SSH_GUARD_MSG" >&2
            return 1
        fi

        # 上轮封禁已过期，清空旧失败计数重新开始统计
        if ((banned_until > 0 && banned_until <= now)); then
            banned_until=0
            fails=()
        fi

        fails+=("$now")
        local count=${#fails[@]}
        if ((count >= max_failures)); then
            banned_until=$((now + ban_seconds))
            _security_baseline_ssh_guard_write_state "$state_file" "$banned_until" "${fails[@]}" || return 1
            _security_baseline_ssh_guard_ban_ip "$ip"
            printf '%s\n' "$SECURITY_BASELINE_SSH_GUARD_MSG" >&2
            return 1
        fi

        _security_baseline_ssh_guard_write_state "$state_file" 0 "${fails[@]}" || return 1
        printf 'WARN ip=%s failures=%d/%d\n' "$ip" "$count" "$max_failures"
        return 0
    }

    local rc=0
    if command -v flock >/dev/null 2>&1; then
        (
            flock -x 9
            _ssh_guard_update
        ) 9>"$lock_file"
        rc=$?
    else
        _ssh_guard_update
        rc=$?
    fi
    return $rc
}

security_baseline_ssh_guard_record_success() {
    local ip="${1:-}"
    local safe_ip
    safe_ip=$(_security_baseline_ssh_guard_sanitize_ip "$ip") || return 1
    local state_dir="$SECURITY_BASELINE_SSH_GUARD_STATE_DIR"
    local lock_file="$state_dir/.guard.lock"
    if [[ -d "$state_dir" ]] && command -v flock >/dev/null 2>&1; then
        (
            flock -x 9
            rm -f -- "$state_dir/${safe_ip}.state" 2>/dev/null || true
        ) 9>"$lock_file"
    else
        rm -f -- "$state_dir/${safe_ip}.state" 2>/dev/null || true
    fi
    return 0
}

security_baseline_ssh_guard_unban() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk ssh.unban ip "${1:-}" unknown _risk_impl_security_baseline_ssh_guard_unban "$@"
    else
        _risk_impl_security_baseline_ssh_guard_unban "$@"
    fi
}

_risk_impl_security_baseline_ssh_guard_unban() {
    local ip="${1:-}"
    local safe_ip
    safe_ip=$(_security_baseline_ssh_guard_sanitize_ip "$ip") || {
        _security_baseline_msg_err "无效的源 IP: $ip"
        return 1
    }
    local state_dir="$SECURITY_BASELINE_SSH_GUARD_STATE_DIR"
    local lock_file="$state_dir/.guard.lock"
    if [[ -d "$state_dir" ]] && command -v flock >/dev/null 2>&1; then
        (
            flock -x 9 || exit 1
            rm -f -- "$state_dir/${safe_ip}.state" 2>/dev/null || return 1
        ) 9>"$lock_file" || return 1
    else
        rm -f -- "$state_dir/${safe_ip}.state" 2>/dev/null || return 1
    fi
    if [[ "${SECURITY_BASELINE_SSH_GUARD_DRY_RUN:-0}" != "1" ]] && command -v "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" >/dev/null 2>&1; then
        "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" set sshd unbanip "$ip" >/dev/null 2>&1 || {
            _security_baseline_msg_err "本地守卫状态已处理，但无法确认 Fail2ban 解封；请核实权限与实际 jail"
            if [[ -v risk_result ]]; then risk_result=PARTIAL; fi
            return 1
        }
    fi
    _security_baseline_msg_info "已解除 IP 封禁: $ip"
    return 0
}

security_baseline_ssh_guard_status() {
    local now
    now=$(_security_baseline_ssh_guard_now "${1:-}")
    local state_dir="$SECURITY_BASELINE_SSH_GUARD_STATE_DIR"
    printf 'SSH 防爆破守卫策略: 阈值=%s次/%ss, 封禁=%ss\n' \
        "$SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES" \
        "$SECURITY_BASELINE_SSH_GUARD_WINDOW_SECONDS" \
        "$SECURITY_BASELINE_SSH_GUARD_BAN_SECONDS"

    if [[ ! -d "$state_dir" ]]; then
        printf '当前无活跃封禁或失败记录\n'
        return 0
    fi

    local found=0 f
    while IFS= read -r -d '' f; do
        local name ip
        name=$(basename "$f" .state)
        ip="${name//_/:}"
        local -a parsed=()
        mapfile -t parsed < <(_security_baseline_ssh_guard_read_state "$f" "$now" "$SECURITY_BASELINE_SSH_GUARD_WINDOW_SECONDS")
        local banned_until="${parsed[0]:-0}"
        local fail_count=$((${#parsed[@]} - 1))
        if ((banned_until > now)); then
            local rem=$((banned_until - now))
            printf 'BANNED ip=%s remaining=%ss failures=%d (%s)\n' "$ip" "$rem" "$fail_count" "$SECURITY_BASELINE_SSH_GUARD_MSG"
            found=1
        elif ((fail_count > 0)); then
            printf 'WATCHING ip=%s failures=%d/%s\n' "$ip" "$fail_count" "$SECURITY_BASELINE_SSH_GUARD_MAX_FAILURES"
            found=1
        fi
    done < <(find "$state_dir" -maxdepth 1 -type f -name '*.state' -print0 2>/dev/null | sort -z)

    ((found == 0)) && printf '当前无活跃封禁或失败记录\n'
    return 0
}

security_baseline_configure_ssh_3strike_policy() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk ssh.policy host "sshd" unknown _risk_impl_security_baseline_configure_ssh_3strike_policy "$@"
    else
        _risk_impl_security_baseline_configure_ssh_3strike_policy "$@"
    fi
}

_risk_impl_security_baseline_configure_ssh_3strike_policy() {
    local project_root="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    security_baseline_configure_ssh_banner || return 1
    _security_baseline_write_text "$SECURITY_BASELINE_PAM_HOOK_FILE" \
        '# Managed by user-manager: SSH 3-strike 5-minute IP ban hook' \
        '# Include via @include user-manager-ssh-guard in /etc/pam.d/sshd if desired' \
        "auth required pam_exec.so quiet stdout ${project_root}/scripts/rl-ssh-guard.sh --pam" || return 1
    if command -v "$SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN" >/dev/null 2>&1 &&
        command -v "$SECURITY_BASELINE_SYSTEMCTL_BIN" >/dev/null 2>&1; then
        security_baseline_configure_fail2ban_sshd_jail 300 300 3 || return 1
    else
        security_baseline_write_fail2ban_sshd_jail 300 300 3 >/dev/null || return 1
    fi
    _security_baseline_msg_info "已写入 SSH 3次失败封禁5分钟联动策略"
    return 0
}

# ============================================================
# 安全验证函数（从 common.sh 迁移）
# ============================================================

# 检查敏感文件权限
check_sensitive_file_permissions() {
    local files=("$@")
    local issues=()

    for file in "${files[@]}"; do
        if [[ -f "$file" ]]; then
            local perms
            perms=$(stat -c %a "$file" 2>/dev/null || echo "unknown")

            if [[ "$perms" != "600" && "$perms" != "400" && "$perms" != "700" ]]; then
                issues+=("$file:$perms")
                msg_warn "不安全的权限: $file (当前: $perms)"

                if chmod 600 "$file" 2>/dev/null; then
                    msg_ok "已修复权限为 600: $file"
                else
                    msg_err "无法修复权限: $file"
                fi
            fi
        fi
    done

    if ((${#issues[@]} > 0)); then
        msg_warn "发现 ${#issues[@]} 个文件权限问题"
        return 1
    fi

    return 0
}

# 验证路径安全（防止路径遍历）
validate_path_safety() {
    local path="$1"
    local allow_tmp="${2:-false}"

    local real_path
    real_path=$(realpath -m "$path" 2>/dev/null || echo "")

    if [[ -z "$real_path" ]]; then
        msg_err "无效路径: $path"
        return 1
    fi

    if [[ "$path" =~ \.\. ]]; then
        msg_warn "路径包含相对路径符号: $path"
    fi

    local allowed_dirs=("/home" "/mnt" "/opt" "/var/backups")
    if [[ "$allow_tmp" == "true" ]]; then
        allowed_dirs+=("/tmp")
    fi

    local in_allowed=false
    for dir in "${allowed_dirs[@]}"; do
        if [[ "$real_path" == "$dir" || "$real_path" == "$dir/"* ]]; then
            in_allowed=true
            break
        fi
    done

    if ! $in_allowed; then
        msg_err "路径不在允许的目录中: $real_path"
        msg_info "允许的目录: ${allowed_dirs[*]}"
        return 1
    fi

    return 0
}

# 验证端口号
validate_port() {
    local port="$1"

    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        msg_err "无效的端口号: $port"
        return 1
    fi

    if ((port < 1 || port > 65535)); then
        msg_err "端口号超出范围 (1-65535): $port"
        return 1
    fi

    if ((port < 1024)); then
        msg_warn "特权端口需要 root 权限: $port"
    fi

    return 0
}

# 验证 IP 地址
validate_ip_address() {
    local ip="$1"
    local regex='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

    if ! [[ "$ip" =~ $regex ]]; then
        msg_err "无效的 IP 地址格式: $ip"
        return 1
    fi

    local IFS='.'
    read -ra octets <<<"$ip"
    for octet in "${octets[@]}"; do
        if ((octet < 0 || octet > 255)); then
            msg_err "IP 地址八位组超出范围: $octet"
            return 1
        fi
    done

    return 0
}

# 验证邮箱地址
validate_email() {
    local email="$1"
    local regex='^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'

    if ! [[ "$email" =~ $regex ]]; then
        msg_err "无效的邮箱地址: $email"
        return 1
    fi

    return 0
}

# 验证配额格式 (如 500G, 1T)
validate_quota_format() {
    local quota="$1"
    local regex='^[0-9]+[KMGT]?$'

    if ! [[ "$quota" =~ $regex ]]; then
        msg_err "无效的配额格式: $quota"
        msg_info "正确格式示例: 500G, 1T, 100M"
        return 1
    fi

    return 0
}
