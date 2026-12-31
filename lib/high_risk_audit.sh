#!/usr/bin/env bash
# Single audit entry; only typed, non-secret target fields are accepted.
if [[ -z "${_UM_RISK_MODULE_DIR:-}" ]]; then
    _UM_RISK_MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
_um_risk_io() {
    command python3 -I "$_UM_RISK_MODULE_DIR/high_risk_audit.py" "$@"
}
audit_high_risk_log_path() { _um_risk_io path; }
audit_query_high_risk() { _um_risk_io query "${1:-50}" "${2:-all}" "${3:-all}"; }
audit_risk_event() { _um_risk_io write "$@"; }

# Use for single, complete actions: STARTED must persist before executing.
# A non-zero action is never recorded as successful. If the result cannot be
# written, retain STARTED and surface an explicit warning, never rerun.
audit_run_risk() {
    local action="$1" kind="$2" target="$3" confirmation="$4"
    shift 4
    local risk_id rc=0 risk_result=SUCCESS risk_confirmation="$confirmation"
    risk_id=$(_um_risk_io id) || return 1
    audit_risk_event "$action" "$kind" "$target" STARTED "$confirmation" "$risk_id" || return 1
    "$@" || rc=$?
    if ((rc != 0)) && [[ "$risk_result" == SUCCESS ]]; then risk_result=FAILED; fi
    if ! audit_risk_event "$action" "$kind" "$target" "$risk_result" "$risk_confirmation" "$risk_id"; then
        printf '操作可能已执行，但审计结果未落盘；请人工核实（不要重复执行）。\n' >&2
        return 1
    fi
    if ((rc == 0)) && [[ "$risk_result" == SUCCESS ]] && [[ "${HIGH_RISK_NOTIFY_DISABLED:-0}" != 1 ]]; then
        case "$action" in
        gpu.policy | timer.install | timer.remove)
            local alert="[USER-MANAGER 高危操作] $action SUCCESS · 详情请查看本机私有审计记录"
            if [[ -n "${HIGH_RISK_ALERT_EMAIL:-}" ]] && declare -F rl_mail_send >/dev/null; then
                rl_mail_send "$HIGH_RISK_ALERT_EMAIL" "[USER-MANAGER] $action" "$alert" 1 >/dev/null 2>&1 || true
            fi
            if [[ -n "${WECOM_WEBHOOK_URL:-}" ]] && declare -F rl_wecom_send_text >/dev/null; then
                rl_wecom_send_text "$alert" >/dev/null 2>&1 || true
            fi
            ;;
        esac
    fi
    return "$rc"
}
audit_risk_rejected() {
    local risk_id
    risk_id=$(_um_risk_io id) || return 1
    audit_risk_event "$1" "$2" "$3" "$4" "$5" "$risk_id"
}
# Compatibility for older success-only callers; deliberately ignore free text and claimed actor.
audit_record_high_risk() {
    audit_risk_rejected "$1" account "${2:-}" SUCCESS unknown
}
audit_is_high_risk_action() {
    case "${1:-}" in
    user.* | password.* | permission.* | quota.* | resource.* | ssh.* | firewall.* | backup.* | gpu.* | timer.* | path.* | smb.*) return 0 ;;
    esac
    return 1
}
