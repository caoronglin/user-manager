#!/usr/bin/env bash
set -euo pipefail
umask 077
project=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
export SUDO_NONINTERACTIVE=1 USER_MANAGER_DATA_BASE="$tmp" USER_MANAGER_BACKUP_ROOT="$tmp/backups" USER_MANAGER_DATA_DIR="$tmp/state" USER_MANAGER_LOG_DIR="$tmp/logs"
export SECURITY_BASELINE_FAIL2BAN_CLIENT_BIN="$tmp/mock-fail2ban"
cat >"$tmp/mock-fail2ban" <<'MOCK'
#!/bin/bash
[[ "$1" == status ]] || exit 9
if [[ "${MOCK_DENIED:-0}" == 1 ]]; then echo permission-denied >&2; exit 1; fi
case "${2:-}" in
    '') printf 'Status\n|- Number of jail: 2\n\`- Jail list: sshd, nginx-http-auth\n' ;;
    sshd) printf 'Status for the jail: sshd\nBanned IP list: 192.0.2.20\n' ;;
    nginx-http-auth) printf 'Status for jail: nginx-http-auth\nBanned IP list: 2001:db8::2\n' ;;
    *) exit 9 ;;
esac
MOCK
chmod 700 "$tmp/mock-fail2ban"
call() { bash "$project/scripts/rl.sh" "$@"; }
out=$(call ssh jails)
[[ "$out" == *192.0.2.20* && "$out" == *2001:db8::2* ]]
out=$(MOCK_DENIED=1 call ssh jails 2>&1) && exit 1
[[ "$out" == *permission-denied* && "$out" == *不可用* ]]
echo 'PASS actual jail listing and denied distinction'
out=$(call resource --ulimit-current)
[[ "$out" == *当前进程* ]]
hard=$(ulimit -H -n)
out=$(call resource --ulimit-plan nofile 1 "$hard")
[[ "$out" == *'ulimit -S -n 1'* ]]
! call resource --ulimit-plan nofile unlimited 10 >/dev/null 2>&1
echo 'PASS ulimit current, session-only plan and invalid soft/hard'
mkdir -p "$tmp/backups/Alice"
touch -d '12 days ago' "$tmp/backups/Alice/full_z_old.tar.xz"
touch -d '9 days ago' "$tmp/backups/Alice/inc_a_new"
touch -d '14 days ago' "$tmp/backups/Alice/full_ignore.tar.xz.sha256"
ln -s "$tmp/backups/Alice/full_z_old.tar.xz" "$tmp/backups/Alice/full_symlink"
out=$(call ops backup-preview "$tmp/backups/Alice" 1 1)
[[ "$out" == *full_z_old.tar.xz* && "$out" != *inc_a_new* && "$out" != *full_symlink* && "$out" != *full_ignore* ]]
[[ -f "$tmp/backups/Alice/full_z_old.tar.xz" ]]
echo 'PASS preview retains newest regardless of naming; no deletion'
source "$project/lib/user_core.sh"
p1=$(get_random_password)
p2=$(get_random_password)
[[ "$p1" =~ ^Aa![0-9a-f]{32}$ && "$p2" =~ ^Aa![0-9a-f]{32}$ && "$p1" != "$p2" && ! -d "$tmp/password_pools" ]]
echo 'PASS strong random credential generation without pool'
