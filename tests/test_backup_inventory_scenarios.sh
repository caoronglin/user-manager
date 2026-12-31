#!/usr/bin/env bash
# Offline scenarios only: no account, daemon, SSH, or real backup data is used.
set -euo pipefail
umask 077
project=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
sandbox=$(mktemp -d)
trap 'rm -rf -- "$sandbox"' EXIT
cd "$sandbox"
export USER_MANAGER_DATA_BASE="$sandbox/data" USER_MANAGER_BACKUP_ROOT="$sandbox/backups"
export USER_MANAGER_DATA_DIR="$sandbox/state" USER_MANAGER_LOG_DIR="$sandbox/logs" SUDO_NONINTERACTIVE=1
mkdir -p backups/Alice/full_01
source "$project/lib/backup_verify.sh"
msg_step() { :; }
msg_ok() { :; }
msg_err() { :; }
msg_warn() { :; }
CHECKSUM_DIR=.checksums
target=backups/Alice/full_01
pass=0
fail=0
check() {
    if "$@"; then
        printf 'PASS %s\n' "$1"
        pass=$((pass + 1))
    else
        printf 'FAIL %s\n' "$1"
        fail=$((fail + 1))
    fi
}

relative_manifest() {
    printf 'reads\n' >"$target/sample.fastq"
    generate_backup_checksum "$target" && verify_backup_integrity "$target"
}
check relative_manifest

overlapping_metadata() {
    ! CHECKSUM_DIR="$target/internal" generate_backup_checksum "$target" &&
        [[ ! -e "$target/internal" ]]
}
check overlapping_metadata

scientific_checksum_payload() {
    mkdir -p backups/Alice/full_02
    local p=backups/Alice/full_02
    printf 'published checksums\n' >"$p/SHA256SUMS.sha256"
    generate_backup_checksum "$p" && verify_before_restore "$p" || return 1
    printf 'updated\n' >>"$p/SHA256SUMS.sha256"
    ! verify_before_restore "$p"
}
check scientific_checksum_payload

escaped_names() {
    local p=backups/Alice/full_03
    mkdir -p "$p"
    printf 'line break\n' >"$p/"$'sample\nR1.fastq'
    printf 'backslash\n' >"$p/"$'sample\\R2.fastq'
    generate_backup_checksum "$p" && verify_before_restore "$p" || return 1
    printf 'changed' >>"$p/"$'sample\nR1.fastq'
    ! verify_backup_integrity "$p"
}
check escaped_names

broken_manifest() {
    local p=backups/Alice/full_04
    mkdir -p "$p"
    printf 'file\n' >"$p/reads"
    generate_backup_checksum "$p" && verify_before_restore "$p" || return 1
    printf 'incomplete record\n' >>"$CHECKSUM_DIR/Alice/full_04.sha256"
    ! verify_before_restore "$p"
}
check broken_manifest

legacy_manifest() {
    local p=backups/Alice/full_05
    mkdir -p "$p" .checksums/Alice
    printf 'data\n' >"$p/old reads"
    (cd "$p" && sha256sum './old reads') >.checksums/Alice/full_05.sha256
    verify_before_restore "$p"
}
check legacy_manifest

historical_restore_policy() {
    local p=backups/Alice/full_06
    mkdir -p "$p"
    printf 'legacy fixture' >"$p/"$'old\\noutput.sha256'
    ! USER_MANAGER_ALLOW_UNVERIFIED_RESTORE=0 verify_before_restore "$p" &&
        USER_MANAGER_ALLOW_UNVERIFIED_RESTORE=1 verify_before_restore "$p"
}
check historical_restore_policy

xz_cli_integrity() {
    local user=BackupScenarioOnly archive meta
    archive="$USER_MANAGER_BACKUP_ROOT/$user/full_01.tar.xz"
    meta="$USER_MANAGER_BACKUP_ROOT/.checksums"
    mkdir -p "${archive%/*}" "$sandbox/xz-src"
    printf 'offline dataset' >"$sandbox/xz-src/reads.tsv"
    tar -cJf "$archive" -C "$sandbox/xz-src" . &&
        CHECKSUM_DIR="$meta" generate_backup_checksum "$archive" &&
        bash "$project/scripts/rl.sh" backup verify "$user" >/dev/null 2>&1 || return 1
    printf 'damaged' >>"$archive"
    ! bash "$project/scripts/rl.sh" backup verify "$user" >/dev/null 2>&1
}
check xz_cli_integrity

cat >hosts.conf <<'ROWS'
host_id|display_name|provider|address|port|user|groups|tags|enabled
local|Workstation|local||||dev|local|yes
alpha|Node A|ssh|alpha.example.test|22|ops|gpu|rack-a,ampere|yes
beta|Node B|ssh|beta.example.test|22|ops|gpu|rack-aa|yes
paused|Paused|ssh|paused.example.test|22|ops|gpu|rack-a|no
gamma|Node C|ssh|gamma.example.test|22|ops|cpu|rack-a|yes
ROWS
hosts() { bash "$project/scripts/rl-hosts.sh" --inventory "$sandbox/hosts.conf" "$@"; }
ids() { sed -n '2,$s/|.*//p'; }
offline_tag_list() {
    local rows
    rows=$(hosts list tag:rack-a) && [[ $(printf '%s\n' "$rows" | ids) == $'alpha\ngamma' ]]
}
check offline_tag_list
offline_plan() {
    local plan
    plan=$(hosts probe tag:rack-a --dry-run) &&
        [[ "$plan" == *'plan.host.0=id=alpha;'* && "$plan" == *'plan.host.1=id=gamma;'* &&
            "$plan" == *'summary.not_executed=2'* && "$plan" != *'id=paused;'* ]]
}
check offline_plan
relative_inventory() {
    local rc=0 rows
    rows=$(bash "$project/scripts/rl.sh" hosts --inventory hosts.conf list host:beta) &&
        [[ $(printf '%s\n' "$rows" | ids) == beta ]] || return 1
    bash "$project/scripts/rl-hosts.sh" --inventory "" list >/dev/null 2>&1 || rc=$?
    [[ $rc == 2 ]]
}
check relative_inventory
inventory_compatibility() {
    local all enabled by_group
    all=$(hosts list) && enabled=$(hosts list all) && by_group=$(hosts list group:gpu) &&
        [[ $(printf '%s\n' "$all" | ids) == $'local\nalpha\nbeta\npaused\ngamma' &&
        $(printf '%s\n' "$enabled" | ids) == $'local\nalpha\nbeta\ngamma' &&
        $(printf '%s\n' "$by_group" | ids) == $'alpha\nbeta' ]]
}
check inventory_compatibility
invalid_or_over_limit() {
    local selector rc output
    for selector in tag: tag:absent tag:rack-a; do
        rc=0
        output=$(USER_MANAGER_HOST_TARGET_LIMIT=1 hosts list "$selector" 2>/dev/null) || rc=$?
        [[ $rc == 2 && -z "$output" ]] || return 1
    done
}
check invalid_or_over_limit
printf '%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
