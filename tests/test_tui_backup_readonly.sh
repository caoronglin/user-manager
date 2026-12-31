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
