#!/usr/bin/env bash
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HIGH_RISK_AUDIT_DIR="$tmp/private"
source "$root/lib/high_risk_audit.sh"
marker="$tmp/ran"
secret='SECRET_DO_NOT_LOG_123'
operation() { printf 'yes' >"$marker"; }
audit_run_risk user.delete account demo explicit operation
if audit_run_risk ssh.policy host sshd unknown false; then exit 1; fi
audit_risk_rejected permission.grant account demo DENIED denied
audit_risk_rejected user.delete account demo CANCELLED cancelled
audit_record_high_risk password.change demo "$secret" fake_actor
for i in $(seq 1 12); do audit_run_risk resource.limit account demo explicit true & done
wait
f="$HIGH_RISK_AUDIT_DIR/high_risk_audit.log"
python3 - "$f" <<'P'
import json, os, pwd, sys
from collections import Counter
p=sys.argv[1]
rows=[json.loads(x) for x in open(p)]
assert len(rows)==31, len(rows)
assert all(e['uid']==os.getuid() and e['actor']==pwd.getpwuid(os.getuid()).pw_name for e in rows)
assert 'SECRET_DO_NOT_LOG' not in open(p).read() and 'fake_actor' not in open(p).read()
assert {'STARTED','SUCCESS','FAILED','DENIED','CANCELLED'} <= {e['result'] for e in rows}
assert sum(e['action']=='resource.limit' for e in rows)==24
assert sorted(Counter(e['event_id'] for e in rows).values()).count(2)==14
assert os.stat(p).st_mode & 0o777==0o600
assert os.stat(os.path.dirname(p)).st_mode & 0o777==0o700
P
q=$(audit_query_high_risk 10 ssh FAILED)
[[ "$q" == *ssh.policy*FAILED* && "$q" != *user.delete* ]]
# Unusable logger must prevent the operation, not silently pass. Do not touch the target.
mkdir "$tmp/denied"
chmod 755 "$tmp/denied"
rm "$marker"
if HIGH_RISK_AUDIT_DIR="$tmp/denied" audit_run_risk path.remove path "$marker" explicit operation; then exit 1; fi
[[ ! -e "$marker" ]]
mkdir -m 700 "$tmp/linkdir"
ln -s "$f" "$tmp/linkdir/high_risk_audit.log"
if HIGH_RISK_AUDIT_DIR="$tmp/linkdir" audit_run_risk path.remove path "$marker" explicit operation; then exit 1; fi
[[ ! -e "$marker" ]]
mkdir -m 700 "$tmp/harddir"
ln "$f" "$tmp/harddir/high_risk_audit.log"
if HIGH_RISK_AUDIT_DIR="$tmp/harddir" audit_run_risk path.remove path "$marker" explicit operation; then exit 1; fi
[[ ! -e "$marker" ]]
rm "$tmp/harddir/high_risk_audit.log"
# Rotating files must be included in query, and old ones cleaned only within audit dir.
touch -d '100 days ago' "$f"
audit_risk_rejected user.delete account demo CANCELLED cancelled
[[ -f "$f.1" ]]
q=$(audit_query_high_risk 500 resource SUCCESS)
[[ "$q" == *resource.limit*SUCCESS* ]]
echo 'PASS typed identity/result, no secrets, concurrent records, filters, file safety, flush and rotation'

# Verify a real privilege boundary records DENIED before any command reaches sudo.
(
    export HIGH_RISK_AUDIT_DIR="$tmp/acl" HIGH_RISK_NOTIFY_DISABLED=1 ACL_AUDIT_LOG="$tmp/acl-legacy.log" USER_MANAGER_DATA_DIR="$tmp/state" USER_MANAGER_LOG_DIR="$tmp/logs"
    export LIB_DIR="$root/lib"
    source "$LIB_DIR/common.sh"
    source "$LIB_DIR/config.sh"
    source "$LIB_DIR/access_control.sh"
    source "$LIB_DIR/privilege.sh"
    msg_err() { :; }
    acl_get_current_level() { printf '%s\n' "$ACL_LEVEL_GUEST"; }
    acl_audit_log() { printf '%s\n' "$*" >>"$tmp/legacy-test"; }
    if printf 'demo:%s\n' "$secret" | priv_chpasswd; then exit 1; fi
    q=$(audit_query_high_risk 20 password DENIED)
    [[ "$q" == *password.change.exec*demo*DENIED* && "$q" != *"$secret"* ]]
    [[ "$(cat "$tmp/legacy-test")" != *"$secret"* ]]
)
echo "PASS actual privilege denial is recorded without password or raw command"

mkdir -p "$tmp/mock-project/scripts" "$tmp/mock-project/lib"
cp "$root/scripts/rl-user-manage.sh" "$tmp/mock-project/scripts/"
cat >"$tmp/mock-project/lib/bootstrap.sh" <<'BOOT'
um_load_profile() { :; }
require_user() { [[ "$1" == demo ]]; }
priv_chpasswd() {
    IFS= read -r value
    [[ "$value" == demo:CLI_FIXTURE_PASSWORD ]]
}
record_user_event() { :; }
BOOT
printf '%s\n' CLI_FIXTURE_PASSWORD | bash "$tmp/mock-project/scripts/rl-user-manage.sh" passwd demo >/dev/null
echo "PASS CLI password passes the expected account:password payload via stdin"
