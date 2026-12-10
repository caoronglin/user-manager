#!/bin/bash
# config.sh - 配置管理模块 v0.2.2
#
# 环境变量覆盖机制:
#   所有配置项都支持通过环境变量覆盖默认值。
#   环境变量命名规则: USER_MANAGER_<配置项名称>
#   例如: DATA_BASE -> USER_MANAGER_DATA_BASE
#   DATA_DIR -> USER_MANAGER_DATA_DIR, LOG_DIR -> USER_MANAGER_LOG_DIR
#
# 注意: USER_MANAGER_DATA_BASE 是用户家目录挂载点的父目录（默认 /mnt），
#       与运行时数据目录 DATA_DIR 是两个独立变量，不要互相替代。
#
# 使用示例:
#   export USER_MANAGER_DATA_BASE=/data
#   export USER_MANAGER_QUOTA_DEFAULT=$((1000 * 1024**3))
#   bash run.sh

# === 路径配置 ===
# shellcheck disable=SC2034
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 运行时目录可被环境重定向：未设置时回退到源码树内的默认位置，行为与历史一致。
# 用 :- 而非 := 赋值，避免把 DATA_DIR 的值回写进 USER_MANAGER_DATA_DIR，
# 否则同 shell 内 source 之后再改写 DATA_DIR 的调用方会读到陈旧的环境变量。
# 契约、兼容性与回滚见 docs/superpowers/specs/2026-10-02-runtime-dir-injection-design.md
DATA_DIR="${USER_MANAGER_DATA_DIR:-$SCRIPT_DIR/data}"
LOG_DIR="${USER_MANAGER_LOG_DIR:-$SCRIPT_DIR/logs}"
REPORT_DIR="$DATA_DIR/report"

# Parse numeric environment overrides before their values can reach Bash arithmetic.
# Compare decimal strings by length and then byte order so even oversized inputs
# are never evaluated as arithmetic expressions.
_um_config_decimal_lt() {
    local left="$1" right="$2"
    if ((${#left} != ${#right})); then
        ((${#left} < ${#right}))
    else
        [[ "$left" < "$right" ]]
    fi
}

_um_config_uint() {
    local name="$1" value="$2" default="$3" min="$4" max="$5"
    local invalid=false
    local LC_ALL=C

    if [[ ! "$value" =~ ^[0-9]{1,20}$ ]]; then
        invalid=true
    else
        while [[ ${#value} -gt 1 && "${value:0:1}" == 0 ]]; do
            value="${value#0}"
        done
        if _um_config_decimal_lt "$value" "$min" || _um_config_decimal_lt "$max" "$value"; then
            invalid=true
        fi
    fi

    if [[ "$invalid" == true ]]; then
        printf '配置 %s 无效；应为 %s 到 %s 的十进制整数，使用默认值 %s\n' \
            "$name" "$min" "$max" "$default" >&2
        value="$default"
    fi
    printf '%s' "$value"
}

# 校验镜像源基址：必须是 https:// 绝对地址，且只含 URL 安全字符。
# 非法覆盖值回退默认值，避免把 .condarc 写成不可用或被劫持的源。
_um_config_https_base() {
    local name="$1" value="$2" default="$3"
    local LC_ALL=C
    # RFC 3986 允许字符的补集（引号、反斜杠、空白等一律拒绝）
    local disallowed='[^A-Za-z0-9._~:/?#@!$&()*+,;=%-]'

    if [[ "$value" != https://* ]] || [[ "$value" =~ $disallowed ]]; then
        printf '配置 %s 无效；应为 https:// 开头的镜像地址，使用默认值 %s\n' \
            "$name" "$default" >&2
        value="$default"
    fi
    # 去掉结尾斜杠，调用方统一用 "${BASE}/path" 拼接，避免出现双斜杠
    value="${value%/}"
    printf '%s' "$value"
}

DATA_BASE="${USER_MANAGER_DATA_BASE:-/mnt}"
if [[ -n "${USER_MANAGER_BACKUP_ROOT:-}" ]]; then
    BACKUP_ROOT="$USER_MANAGER_BACKUP_ROOT"
elif [[ -d "/mnt/backup/rsnapshot" ]]; then
    BACKUP_ROOT="/mnt/backup/rsnapshot"
else
    BACKUP_ROOT="$DATA_DIR/backups"
fi
MANUAL_BACKUP="${USER_MANAGER_MANUAL_BACKUP:-$BACKUP_ROOT/manual}"
DISABLED_USERS_FILE="${USER_MANAGER_DISABLED_USERS_FILE:-$DATA_DIR/disabled_users.txt}"
USER_CREATION_LOG="${USER_MANAGER_USER_CREATION_LOG:-$DATA_DIR/created_users.txt}"
USER_REPORT_DIR="${USER_MANAGER_USER_REPORT_DIR:-$REPORT_DIR}"
USER_PORT_MAP_FILE="${USER_MANAGER_USER_PORT_MAP_FILE:-$DATA_DIR/user_port_map.txt}"
# 密码池目录（每次执行生成带时间戳的新池）
PASSWORD_POOL_DIR="${USER_MANAGER_PASSWORD_POOL_DIR:-$DATA_DIR/password_pools}"
PASSWORD_POOL_FILE="${USER_MANAGER_PASSWORD_POOL_FILE:-$PASSWORD_POOL_DIR/password_pool.txt}"
PASSWORD_POOL_KEEP="$(_um_config_uint USER_MANAGER_PASSWORD_POOL_KEEP "${USER_MANAGER_PASSWORD_POOL_KEEP:-5}" 5 0 1000)" # 保留最近 N 个密码池
USER_CONFIG_FILE="${USER_MANAGER_USER_CONFIG_FILE:-$DATA_DIR/user_config.json}"
EMAIL_CONFIG_FILE="${USER_MANAGER_EMAIL_CONFIG_FILE:-$DATA_DIR/email_config.json}"
DNS_CONFIG_FILE="${USER_MANAGER_DNS_CONFIG_FILE:-$DATA_DIR/dns_whitelist.txt}"
JOB_STATS_DIR="${USER_MANAGER_JOB_STATS_DIR:-$DATA_DIR/job_stats}"
SYMLINK_LOG="${USER_MANAGER_SYMLINK_LOG:-$LOG_DIR/symlink.log}"
PASSWORD_ROTATE_LOG="${USER_MANAGER_PASSWORD_ROTATE_LOG:-$LOG_DIR/password_rotate.log}"
SYSTEM_LOG="${USER_MANAGER_SYSTEM_LOG:-$LOG_DIR/system.log}"

# === 磁盘配置 ===
if [[ -n "${USER_MANAGER_ALL_DISKS:-}" ]]; then
    read -r -a ALL_DISKS <<<"${USER_MANAGER_ALL_DISKS//,/ }"
else
    ALL_DISKS=()
    if [[ -d "$DATA_BASE" ]]; then
        while IFS= read -r _um_dpath; do
            [[ -n "$_um_dpath" ]] || continue
            _um_dnum="${_um_dpath##*/data}"
            _um_dnum="${_um_dnum#0}"
            [[ "$_um_dnum" =~ ^[0-9]+$ ]] && ALL_DISKS+=("$_um_dnum")
        done < <(find "$DATA_BASE" -maxdepth 1 -mindepth 1 -type d -regex '.*/data[0-9]+' 2>/dev/null | sort)
    fi
fi

# === 资源配额配置 ===
DEFAULT_CPU_QUOTA="${USER_MANAGER_DEFAULT_CPU_QUOTA:-50%}"
DEFAULT_MEMORY_LIMIT="${USER_MANAGER_DEFAULT_MEMORY_LIMIT:-8G}"
QUOTA_DEFAULT="$(_um_config_uint USER_MANAGER_QUOTA_DEFAULT "${USER_MANAGER_QUOTA_DEFAULT:-$((500 * 1024 ** 3))}" "$((500 * 1024 ** 3))" 0 9223372036854775807)" # 500GB

# === systemd 配置 ===
RESOURCE_LIMIT_FILENAME="${USER_MANAGER_RESOURCE_LIMIT_FILENAME:-90-user-manager-limits.conf}"

# === 备份配置 ===
BACKUP_AUTO_VERIFY="${USER_MANAGER_BACKUP_AUTO_VERIFY:-true}"
BACKUP_FORMAT="${USER_MANAGER_BACKUP_FORMAT:-zstd}"
BACKUP_COMPRESS_LEVEL="$(_um_config_uint USER_MANAGER_BACKUP_COMPRESS_LEVEL "${USER_MANAGER_BACKUP_COMPRESS_LEVEL:-9}" 9 1 19)"
BACKUP_MIN_KEEP="$(_um_config_uint USER_MANAGER_BACKUP_MIN_KEEP "${USER_MANAGER_BACKUP_MIN_KEEP:-3}" 3 0 1000)"
BACKUP_RETENTION_DAYS="$(_um_config_uint USER_MANAGER_BACKUP_RETENTION_DAYS "${USER_MANAGER_BACKUP_RETENTION_DAYS:-7}" 7 0 36500)"
BACKUP_CHECKSUM_DIR="${BACKUP_ROOT}/.checksums"

# === 磁盘使用率阈值 ===
DISK_WARNING_THRESHOLD="$(_um_config_uint USER_MANAGER_DISK_WARNING_THRESHOLD "${USER_MANAGER_DISK_WARNING_THRESHOLD:-90}" 90 0 100)"

# === 密码轮换配置 ===
PASSWORD_ROTATE_INTERVAL_DAYS="$(_um_config_uint USER_MANAGER_PASSWORD_ROTATE_INTERVAL_DAYS "${USER_MANAGER_PASSWORD_ROTATE_INTERVAL_DAYS:-90}" 90 1 36500)"

# === Miniforge 配置 ===
MINIFORGE_INSTALLER="${USER_MANAGER_MINIFORGE_INSTALLER:-$SCRIPT_DIR/Miniforge.sh}"
MINIFORGE_DEFAULT_PATH="${USER_MANAGER_MINIFORGE_DEFAULT_PATH:-.miniforge}"
CONDARC_TEMPLATE="${USER_MANAGER_CONDARC_TEMPLATE:-$DATA_DIR/condarc.template}"
# Conda/Mamba 镜像源基址（默认教育网联合镜像站，可用 USER_MANAGER_CONDA_MIRROR 覆盖）
CONDA_MIRROR_BASE="$(_um_config_https_base USER_MANAGER_CONDA_MIRROR "${USER_MANAGER_CONDA_MIRROR:-https://mirrors.cernet.edu.cn/anaconda}" "https://mirrors.cernet.edu.cn/anaconda")"

# === 初始化目录结构 ===
init_directories() {
    # 仅创建项目本地目录；外部系统目录（如备份根目录）由对应操作按需创建
    local dirs=("$DATA_DIR" "$REPORT_DIR" "$JOB_STATS_DIR" "$LOG_DIR" "$PASSWORD_POOL_DIR")
    for dir in "${dirs[@]}"; do
        [[ -d "$dir" ]] || mkdir -p "$dir" 2>/dev/null || {
            msg_err "无法创建目录: $dir"
            return 1
        }
    done
    return 0
}

init_groups() { return 0; }

init_log_file() {
    if [[ ! -f "$USER_CREATION_LOG" ]] || [[ ! -s "$USER_CREATION_LOG" ]]; then
        printf 'timestamp,username,action,user_type,mountpoint,home,quota_gb\n' >"$USER_CREATION_LOG"
    fi
}

# load_config 是入口初始化步骤，不是纯读取函数。
# 它会创建项目本地目录、初始化日志头、检查敏感文件权限，
# 并按配置清理旧密码池。调用方应在程序启动早期执行一次。
load_config() {
    init_directories || return 1
    init_groups || return 1
    init_log_file || return 1

    # 检查敏感文件权限
    if declare -f check_sensitive_file_permissions &>/dev/null; then
        check_sensitive_file_permissions \
            "$USER_CONFIG_FILE" \
            "$EMAIL_CONFIG_FILE" \
            "$PASSWORD_POOL_FILE" \
            "$DNS_CONFIG_FILE" 2>/dev/null || true
    fi

    # 清理旧密码池（保留最近 N 个）
    if declare -f cleanup_old_password_pools &>/dev/null; then
        cleanup_old_password_pools "$PASSWORD_POOL_KEEP" 2>/dev/null || true
    fi

    return 0
}
