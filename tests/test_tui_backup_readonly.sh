#!/usr/bin/env bash
# Read-only logic test. All snapshots are temporary local fixture files.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
LIB_DIR="$root/lib"
source "$LIB_DIR/backup_core.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
dir="$tmp/alice"
mkdir -p "$dir/inc_old" "$dir/full_new" "$dir/pre_restore_previous"
touch -d '30 days ago' "$dir/inc_old" "$dir/pre_restore_previous"
touch -d '10 days ago' "$dir/full_new"
touch "$dir/metadata.json" "$dir/full_new.sha256"
out=$(backup_retention_preview "$dir" 1 1)
[[ "$out" == *"候选: $dir/inc_old"* && "$out" != *"候选: $dir/pre_restore_previous"* && "$out" != *"候选: $dir/full_new"* ]]
mapfile -d '' -t list < <(_backup_restore_rows "$dir")
[[ "${list[0]#* }" == "$dir/full_new" && ${#list[@]} == 3 ]]
[[ -d "$dir/inc_old" && -d "$dir/full_new" && -d "$dir/pre_restore_previous" ]]
echo 'PASS: read-only preview matches automatic scope; newest restore ignores metadata and prefix order'

# Benign write-error fixture: the target parent simply does not exist.
source "$LIB_DIR/miniforge_core.sh"
msg_step() { :; }
msg_warn() { :; }
msg_info() { :; }
msg_ok() { :; }
msg_err() { :; }
priv_chown() { :; }
CONDARC_TEMPLATE="$tmp/no-template"
if configure_condarc_for_user alice "$tmp/absent/conda" 2>/dev/null; then
    echo "expected a missing destination to report failure" >&2
    exit 1
fi
echo "PASS: a Conda configuration write failure is not reported as success"
# An existing environment must survive a reinstall attempt, regardless of prompts.
get_user_home() { printf '%s\n' "$tmp"; }
check_miniforge_installer() { :; }
check_disk_space_for_miniforge() { :; }
confirm_action() { return 0; }
who=$(id -un)
mkdir -p "$tmp/existing"
printf 'keep' >"$tmp/existing/marker"
if install_miniforge_for_user "$who" "$tmp/existing"; then exit 1; fi
[[ "$(cat "$tmp/existing/marker")" == keep ]]
echo "PASS: an existing Miniforge directory is never deleted during installation"

# Simulate a failed installer that wrote a partial binary: do not report success.
C_BOLD= C_RESET= MINIFORGE_INSTALLER="$tmp/fixture-installer"
cat >"$MINIFORGE_INSTALLER" <<'FIXTURE'
#!/usr/bin/env bash
mkdir -p "$3/bin"
touch "$3/bin/conda"
exit 7
FIXTURE
if (
    set +o pipefail
    install_miniforge_for_user "$who" "$tmp/fresh"
); then exit 1; fi
[[ -f "$tmp/fresh/bin/conda" ]]
echo "PASS: installer exit status wins even with a partial binary; partial files are preserved"

# Simulate cron exclusively through a fixture file; never read or install a host crontab.
source "$LIB_DIR/system_core.sh"
state="$tmp/fake-cron"
target="/usr/local/bin/backup_user_alice.sh"
unrelated="0 3 * * * /some/other/program"
comment="# commented $target"
printf '%s\n' "$unrelated" "$comment" "0 1 * * * $target" >"$state"
before=$(cat "$state")
calls="$tmp/install-calls"
priv_crontab() {
    if [[ "$1" == -l ]]; then
        case "${cron_mode:-ok}" in
        denied)
            echo 'no permission' >&2
            return 1
            ;;
        absent)
            echo 'no crontab for root' >&2
            return 1
            ;;
        esac
        cat "$state"
    else
        echo install >>"$calls"
        cat >"$state"
    fi
}
if cron_mode=denied set_root_crontab_script_line "$target" "0 5 * * * $target" 2>/dev/null; then exit 1; fi
[[ "$(cat "$state")" == "$before" && ! -e "$calls" ]]
set_root_crontab_script_line "$target" "0 5 * * * $target"
[[ "$(wc -l <"$calls")" -eq 1 && "$(cat "$state")" == "$(printf '%s\n' "$unrelated" "$comment" "0 5 * * * $target")" ]]
move_root_crontab_script "$target" "/usr/local/bin/new.sh"
[[ "$(tail -n 1 "$state")" == '0 5 * * * /usr/local/bin/new.sh' ]]
rewrite_root_crontab_without_literal '/usr/local/bin/new.sh'
[[ "$(cat "$state")" == "$(printf '%s\n' "$unrelated" "$comment")" ]]
cron_mode=absent set_root_crontab_script_line "$target" "0 5 * * * $target"
[[ "$(cat "$state")" == "0 5 * * * $target" ]]
echo "PASS: denied cron reads make no writes; a known empty table works; one install preserves unrelated tasks and comments"

BACKUP_ROOT="$tmp/catalog"
mkdir -p "$BACKUP_ROOT/demo/full_fixture"
idx="$BACKUP_ROOT/demo/.backup_index.json"
printf 'broken catalog' >"$idx"
if update_backup_index demo full "$BACKUP_ROOT/demo/full_fixture" 2>/dev/null; then exit 1; fi
[[ "$(cat "$idx")" == 'broken catalog' && -d "$BACKUP_ROOT/demo/full_fixture" ]]
rm -- "$idx"
update_backup_index demo full "$BACKUP_ROOT/demo/full_fixture"
jq -e '.backups[0].id == "full_fixture" and .backups[0].depends_on == null' "$idx" >/dev/null
echo "PASS: an unparseable catalog is preserved and reported; a fresh catalog is valid JSON"
