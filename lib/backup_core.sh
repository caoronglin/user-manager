#!/bin/bash
# backup_core.sh - 备份管理核心模块 v5.0
# 提供用户数据备份、恢复、定时任务管理、批量备份功能
# 改进：安全的 rsync 参数构建（无 eval）、修复并行备份路径、彩色输出

# === 加载统一排除模块 ===
# shellcheck disable=SC1091
source "$LIB_DIR/backup_excludes.sh"

# ============================================================
#  0. 压缩归档格式解析与打包/解包辅助
# ============================================================

_backup_archive_ext() {
    case "${1:-}" in
    zstd) printf '.tar.zst\n' ;;
    squashfs) printf '.sqfs\n' ;;
    cram) printf '.cramfs\n' ;;
    xz) printf '.tar.xz\n' ;;
    *) printf '\n' ;;
    esac
}

_backup_detect_format() {
    local target="${1:-}"
    case "$target" in
    *.tar.zst) printf 'zstd\n' ;;
    *.sqfs) printf 'squashfs\n' ;;
    *.cramfs) printf 'cram\n' ;;
    *.tar.xz) printf 'xz\n' ;;
    *)
        if [[ -d "$target" ]]; then
            printf 'rsync\n'
        else
            printf 'unknown\n'
        fi
        ;;
    esac
}

_backup_resolve_effective_format() {
    local requested="${1:-${BACKUP_FORMAT:-zstd}}"
    requested=$(printf '%s' "$requested" | tr '[:upper:]' '[:lower:]')
    case "$requested" in
    cram | cramfs)
        if command -v mkfs.cramfs &>/dev/null; then
            printf 'cram\n'
        elif command -v mksquashfs &>/dev/null; then
            printf 'squashfs\n'
        elif command -v zstd &>/dev/null; then
            printf 'zstd\n'
        else
            printf 'rsync\n'
        fi
        ;;
    squashfs | sqfs)
        if command -v mksquashfs &>/dev/null; then
            printf 'squashfs\n'
        elif command -v zstd &>/dev/null; then
            printf 'zstd\n'
        else
            printf 'rsync\n'
        fi
        ;;
    zstd | tar.zst | auto)
        if command -v zstd &>/dev/null; then
            printf 'zstd\n'
        elif command -v xz &>/dev/null; then
            printf 'xz\n'
        elif command -v mksquashfs &>/dev/null; then
            printf 'squashfs\n'
        else
            printf 'rsync\n'
        fi
        ;;
    xz | tar.xz)
        if command -v xz &>/dev/null; then
            printf 'xz\n'
        elif command -v zstd &>/dev/null; then
            printf 'zstd\n'
        else
            printf 'rsync\n'
        fi
        ;;
    rsync | dir | none)
        printf 'rsync\n'
        ;;
    *)
        if command -v zstd &>/dev/null; then
            printf 'zstd\n'
        else
            printf 'rsync\n'
        fi
        ;;
    esac
}

_backup_compress_dir() {
    local src_dir="$1"
    local archive_path="$2"
    local fmt="$3"
    local level="${BACKUP_COMPRESS_LEVEL:-9}"
    if [[ ! "$level" =~ ^[0-9]+$ ]] || ((level < 1 || level > 19)); then
        level=9
    fi
    local tmp_archive
    tmp_archive=$(mktemp "${archive_path}.tmp.XXXXXX") || return 1
    rm -f -- "$tmp_archive" 2>/dev/null || true
    case "$fmt" in
    zstd)
        if tar --numeric-owner -cf - -C "$src_dir" . | zstd -T0 "-${level}" -q -f -o "$tmp_archive"; then
            mv -f -- "$tmp_archive" "$archive_path"
            return 0
        fi
        ;;
    squashfs)
        if mksquashfs "$src_dir" "$tmp_archive" -comp zstd -noappend -quiet 2>/dev/null ||
            mksquashfs "$src_dir" "$tmp_archive" -comp xz -noappend -quiet 2>/dev/null ||
            mksquashfs "$src_dir" "$tmp_archive" -noappend -quiet; then
            mv -f -- "$tmp_archive" "$archive_path"
            return 0
        fi
        ;;
    cram)
        if command -v mkfs.cramfs &>/dev/null && mkfs.cramfs "$src_dir" "$tmp_archive"; then
            mv -f -- "$tmp_archive" "$archive_path"
            return 0
        fi
        ;;
    xz)
        if tar --numeric-owner -cf - -C "$src_dir" . | xz -T0 -6 -q >"$tmp_archive"; then
            mv -f -- "$tmp_archive" "$archive_path"
            return 0
        fi
        ;;
    *)
        return 1
        ;;
    esac
    rm -f -- "$tmp_archive" 2>/dev/null || true
    return 1
}

_backup_extract_archive() {
    local archive_path="$1"
    local dest_dir="$2"
    local fmt
    fmt=$(_backup_detect_format "$archive_path")
    mkdir -p "$dest_dir" || return 1

    case "$fmt" in
    zstd)
        zstd -dc -- "$archive_path" | tar --numeric-owner -xf - -C "$dest_dir"
        ;;
    xz)
        xz -dc -- "$archive_path" | tar --numeric-owner -xf - -C "$dest_dir"
        ;;
    squashfs)
        unsquashfs -f -q -d "$dest_dir" "$archive_path"
        ;;
    cram)
        if command -v cramfsck &>/dev/null; then
            cramfsck -x "$dest_dir" "$archive_path"
        else
            local mnt_dir
            mnt_dir=$(mktemp -d) || return 1
            if priv_mount -o loop,ro -t cramfs "$archive_path" "$mnt_dir" 2>/dev/null; then
                rsync -a "$mnt_dir/" "$dest_dir/"
                local rc=$?
                priv_umount "$mnt_dir" 2>/dev/null || true
                rmdir "$mnt_dir" 2>/dev/null || true
                return $rc
            fi
            rmdir "$mnt_dir" 2>/dev/null || true
            msg_err "缺少 cramfsck 或无法挂载 cramfs 镜像: $archive_path"
            return 1
        fi
        ;;
    *)
        return 1
        ;;
    esac
}

_backup_list_points() {
    local user_backup_dir="$1"
    find "$user_backup_dir" -maxdepth 1 \( -type d -o -type f \) \
        ! -path "$user_backup_dir" \
        ! -name '.*' ! -name '*.sha256' ! -name '*.tmp.*' ! -name '*.log' \
        -print0 2>/dev/null | sort -z
}

# ============================================================
#  1. show_backup_status  —— 显示用户备份历史
# ============================================================
show_backup_status() {
    local username="${1:-}"

    if [[ -z "$username" ]]; then
        msg_err "用户名不能为空"
        return 1
    fi
    if [[ ! "$username" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ || "$username" == *".."* ]]; then
        msg_err "非法用户名: $username"
        return 1
    fi

    local user_backup_dir="$BACKUP_ROOT/$username"

    draw_header "备份状态 — $username"

    if [[ ! -d "$user_backup_dir" ]]; then
        msg_info "用户 ${C_BOLD}$username${C_RESET} 没有备份记录"
        return 0
    fi

    draw_info_card "备份目录:" "$user_backup_dir"
    echo ""

    # 表头
    printf "  ${C_DIM}%-34s %-10s %-20s %s${C_RESET}\n" "备份点" "格式" "时间" "大小"
    draw_line 74

    local backup_count=0
    while IFS= read -r -d '' backup_item; do
        local bname btime bsize bfmt
        bname=$(basename "$backup_item")
        btime=$(stat -c %y "$backup_item" 2>/dev/null | cut -d'.' -f1)
        bsize=$(du -sh "$backup_item" 2>/dev/null | cut -f1)
        bfmt=$(_backup_detect_format "$backup_item")

        # 根据类型上色
        local color="$C_RESET"
        [[ "$bname" == full_* ]] && color="$C_BGREEN"

        printf "  ${color}%-34s${C_RESET} %-10s %-20s ${C_BOLD}%s${C_RESET}\n" "$bname" "$bfmt" "$btime" "$bsize"
        ((backup_count += 1))
    done < <(_backup_list_points "$user_backup_dir")

    echo ""
    if [[ $backup_count -eq 0 ]]; then
        msg_info "没有找到备份点"
    else
        msg_ok "共找到 ${C_BOLD}$backup_count${C_RESET} 个备份点"
    fi
}

# ============================================================
#  2. list_backup_users  —— 列出所有有备份的用户
# ============================================================
list_backup_users() {
    if [[ ! -d "$BACKUP_ROOT" ]]; then
        msg_info "备份目录不存在: $BACKUP_ROOT"
        return 0
    fi

    draw_header "已备份用户列表"

    printf "  ${C_DIM}%-24s %-10s %s${C_RESET}\n" "用户名" "备份数" "总大小"
    draw_line 50

    local user_count=0
    while IFS= read -r -d '' user_dir; do
        local uname
        uname=$(basename "$user_dir")
        # 跳过 batch 批次目录、manual 目录及隐藏元数据目录 (.checksums/.excludes/.locks)
        [[ "$uname" == batch_* || "$uname" == "manual" || "$uname" == .* ]] && continue

        local bcount=0
        while IFS= read -r -d '' _; do
            ((bcount += 1))
        done < <(_backup_list_points "$user_dir")
        local tsize
        tsize=$(du -sh "$user_dir" 2>/dev/null | cut -f1)

        printf "  ${C_RESET}%-24s${C_RESET} ${C_BOLD}%-10d${C_RESET} ${C_BGREEN}%s${C_RESET}\n" \
            "$uname" "$bcount" "$tsize"
        ((user_count += 1))
    done < <(find "$BACKUP_ROOT" -maxdepth 1 -type d ! -path "$BACKUP_ROOT" -print0 2>/dev/null | sort -z)

    echo ""
    msg_ok "共 ${C_BOLD}$user_count${C_RESET} 个用户有备份"
}

# ============================================================
#  3. manual_backup_user  —— 手动备份用户数据
# ============================================================
manual_backup_user() {
    local username="$1"
    local requested_fmt="${2:-${BACKUP_FORMAT:-zstd}}"

    if [[ -z "$username" ]]; then
        msg_err "用户名不能为空"
        return 1
    fi

    if ! id "$username" &>/dev/null; then
        msg_err "用户 ${C_BOLD}$username${C_RESET} 不存在"
        return 1
    fi

    local user_home
    user_home=$(get_user_home "$username")
    if [[ -z "$user_home" || ! -d "$user_home" ]]; then
        msg_err "无法获取用户 ${C_BOLD}$username${C_RESET} 的主目录"
        return 1
    fi

    local effective_fmt ext
    effective_fmt=$(_backup_resolve_effective_format "$requested_fmt")
    ext=$(_backup_archive_ext "$effective_fmt")
    if [[ "$requested_fmt" != "$effective_fmt" && "$requested_fmt" != "auto" ]]; then
        msg_warn "请求格式 '$requested_fmt' 在当前主机工具链下不可用，已自动选用 '$effective_fmt'"
    fi

    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)

    # 查找最近一次目录备份用于 rsync 增量（--link-dest）
    local last_backup=""
    local backup_type="full"
    if [[ "$effective_fmt" == "rsync" && -d "$BACKUP_ROOT/$username" ]]; then
        last_backup=$(find "$BACKUP_ROOT/$username" -maxdepth 1 -type d \
            \( -name 'inc_*' -o -name 'full_*' -o -name '2*' \) 2>/dev/null | sort -r | head -n1)
        if [[ -n "$last_backup" && -d "$last_backup" ]]; then
            backup_type="incremental"
        fi
    fi

    local backup_target
    if [[ "$effective_fmt" == "rsync" ]]; then
        backup_target="$BACKUP_ROOT/$username/inc_${timestamp}"
        [[ "$backup_type" == "full" ]] && backup_target="$BACKUP_ROOT/$username/full_${timestamp}"
    else
        backup_target="$BACKUP_ROOT/$username/full_${timestamp}${ext}"
    fi

    # 路径穿越防护：规范化后必须位于 BACKUP_ROOT 下
    local canonical
    canonical=$(realpath -m -- "$backup_target")
    case "$canonical" in
    "$BACKUP_ROOT"/*) ;;
    *)
        msg_err "安全拒绝: 备份路径不在 BACKUP_ROOT 下: $backup_target"
        return 1
        ;;
    esac

    local stage_dir="$backup_target"
    if [[ "$effective_fmt" != "rsync" ]]; then
        stage_dir="$BACKUP_ROOT/$username/.stage_${timestamp}_$$"
    fi

    draw_header "手动备份 — $username"
    draw_info_card "源目录:" "$user_home"
    draw_info_card "备份到:" "$backup_target"
    draw_info_card "存储格式:" "$effective_fmt"
    if [[ "$backup_type" == "incremental" ]]; then
        draw_info_card "备份类型:" "增量 (基于 $(basename "$last_backup"))" "$C_RESET"
    else
        draw_info_card "备份类型:" "全量 (独立完整快照)" "$C_RESET"
    fi
    echo ""

    # 创建工作目录
    if ! priv_mkdir -p "$stage_dir"; then
        msg_err "创建备份工作目录失败"
        return 1
    fi

    local start_ts
    start_ts=$(date +%s)

    if ! command -v rsync &>/dev/null; then
        msg_warn "rsync 未安装，使用 cp 命令暂存数据（速度较慢）"
        if ! priv_cp -a "$user_home/." "$stage_dir/"; then
            msg_err "cp 备份失败"
            priv_rm -rf "$stage_dir"
            return 1
        fi
    else
        msg_step "使用 rsync 进行${backup_type}同步..."
        local -a rsync_args=(-av --delete)
        if [[ "$backup_type" == "incremental" && -n "$last_backup" ]]; then
            rsync_args+=(--link-dest="$last_backup")
        fi
        build_rsync_exclude_args rsync_args
        rsync_args+=("$user_home/" "$stage_dir/")

        if ! priv_rsync "${rsync_args[@]}"; then
            msg_err "rsync 备份失败"
            priv_rm -rf "$stage_dir"
            return 1
        fi
    fi

    if [[ "$effective_fmt" != "rsync" ]]; then
        msg_step "正在打包高压缩归档 ($effective_fmt -> $(basename "$backup_target"))..."
        if ! _backup_compress_dir "$stage_dir" "$backup_target" "$effective_fmt"; then
            msg_err "高压缩备份打包失败 ($effective_fmt)"
            priv_rm -rf "$stage_dir"
            rm -f -- "$backup_target" 2>/dev/null || true
            return 1
        fi
        priv_rm -rf "$stage_dir"
    fi

    local end_ts elapsed bsize
    end_ts=$(date +%s)
    elapsed=$((end_ts - start_ts))
    bsize=$(du -sh "$backup_target" 2>/dev/null | cut -f1)

    echo ""
    local incomplete=0
    if [[ "${BACKUP_AUTO_VERIFY:-true}" == true ]]; then
        if ! declare -F auto_checksum_after_backup >/dev/null || ! auto_checksum_after_backup "$backup_target" "$username"; then
            msg_warn "文件已保留，但校验清单未生成"
            incomplete=1
        fi
    fi
    if ! update_backup_index "$username" "$backup_type" "$backup_target" "${last_backup:-}"; then
        msg_warn "文件已保留，但备份索引未更新；请检查现有索引、jq 和目录权限"
        incomplete=1
    fi
    if ((incomplete)); then
        record_user_event "$username" "backup_partial" "手动备份未完成验证或登记: $backup_target"
        return 1
    fi
    msg_ok "备份完成"
    draw_info_card "备份类型:" "$backup_type ($effective_fmt)"
    draw_info_card "备份大小:" "$bsize"
    draw_info_card "耗时:" "${elapsed}s"
    record_user_event "$username" "backup" "手动${backup_type}(${effective_fmt})备份到 $backup_target"
    return 0
}

# ============================================================
#  4. restore_user_backup  —— 恢复用户数据
# ============================================================
# NUL-separated rows: newest first; metadata, partials and symlinks are not restore points.
_backup_restore_rows() {
    local dir="$1"
    find "$dir" -mindepth 1 -maxdepth 1 \
        \( \( -type d \( -name 'full_*' -o -name 'inc_*' -o -name 'auto_*' -o -name 'pre_restore_*' -o -name '2[0-9][0-9][0-9]*' \) \) \
        -o \( -type f \( -name '*.tar.zst' -o -name '*.tar.xz' -o -name '*.sqfs' -o -name '*.cramfs' \) \) \) \
        ! -name '.*' ! -name '*.tmp*' -printf '%T@ %p\0' | LC_ALL=C sort -z -nr
}

restore_user_backup() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk backup.restore account "${1:-}" unknown _risk_impl_restore_user_backup "$@"
    else
        _risk_impl_restore_user_backup "$@"
    fi
}

_risk_impl_restore_user_backup() {
    local username="$1"
    local backup_name="$2"

    if [[ -z "$username" ]]; then
        msg_err "用户名不能为空"
        return 1
    fi

    if [[ ! "$username" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ || "$username" == *".."* ]]; then
        msg_err "无效的恢复账号"
        return 1
    fi
    local user_backup_dir="$BACKUP_ROOT/$username"
    if [[ -L "$user_backup_dir" ]]; then
        msg_err "恢复源必须是账号自身的备份目录"
        return 1
    fi

    # 路径穿越防护：规范化后必须位于 BACKUP_ROOT 下
    local canonical
    canonical=$(realpath -m -- "$user_backup_dir")
    case "$canonical" in
    "$BACKUP_ROOT"/*) ;;
    *)
        msg_err "安全拒绝: 备份目录不在 BACKUP_ROOT 下: $user_backup_dir"
        return 1
        ;;
    esac

    if [[ ! -d "$user_backup_dir" ]]; then
        msg_err "用户 ${C_BOLD}$username${C_RESET} 没有备份记录"
        return 1
    fi

    # 如果未指定备份点，使用最新的（支持压缩归档与传统目录）
    local backup_target=""
    if [[ -z "$backup_name" ]]; then
        local latest_row
        if IFS= read -r -d '' latest_row < <(_backup_restore_rows "$user_backup_dir"); then
            backup_target="${latest_row#* }"
        fi
        if [[ -z "$backup_target" ]]; then
            msg_err "没有找到可用的备份点"
            return 1
        fi
        backup_name=$(basename "$backup_target")
    else
        if [[ "$backup_name" == */* || "$backup_name" == .* ]]; then
            msg_err "恢复点必须是本账号目录中的快照名称"
            return 1
        fi
        backup_target="$user_backup_dir/$backup_name"
        if [[ ! -e "$backup_target" ]]; then
            local candidate_ext
            for candidate_ext in .tar.zst .sqfs .cramfs .tar.xz; do
                if [[ -f "${backup_target}${candidate_ext}" ]]; then
                    backup_target="${backup_target}${candidate_ext}"
                    backup_name=$(basename "$backup_target")
                    break
                fi
            done
        fi

        if [[ -L "$backup_target" ]]; then
            msg_err "恢复点不能是符号链接"
            return 1
        fi
        # An explicit restore point must belong to this account, not just BACKUP_ROOT.
        canonical=$(realpath -m -- "$backup_target")
        case "$canonical" in
        "$user_backup_dir"/*) ;;
        *)
            msg_err "安全拒绝: 备份点路径不在 BACKUP_ROOT 下: $backup_name"
            return 1
            ;;
        esac

        if [[ ! -d "$backup_target" && ! -f "$backup_target" ]]; then
            msg_err "备份点不存在: ${C_BOLD}$backup_name${C_RESET}"
            return 1
        fi
    fi

    if ! id "$username" &>/dev/null; then
        msg_err "用户 ${C_BOLD}$username${C_RESET} 不存在，无法恢复"
        return 1
    fi

    local user_home
    user_home=$(get_user_home "$username")
    if [[ -z "$user_home" ]]; then
        msg_err "无法获取用户 ${C_BOLD}$username${C_RESET} 的主目录"
        return 1
    fi

    draw_header "恢复备份 — $username"
    draw_info_card "备份点:" "$backup_name"
    draw_info_card "备份来源:" "$backup_target"
    draw_info_card "恢复到:" "$user_home"
    echo ""

    msg_warn "此操作将覆盖用户 ${C_BOLD}$username${C_RESET} 当前的所有数据！"
    echo ""

    if ! confirm_action "确认要恢复吗？"; then
        msg_info "已取消恢复操作"
        if [[ -v risk_result ]]; then
            risk_result=CANCELLED
            risk_confirmation=cancelled
        fi
        return 0
    fi
    if [[ -v risk_confirmation ]]; then risk_confirmation=explicit; fi

    # 目标备份不完整时拒绝恢复；需由调用入口加载 backup_verify.sh。
    if ! declare -F verify_before_restore >/dev/null 2>&1; then
        msg_err "恢复已取消：备份校验模块未加载，禁止跳过安全检查"
        return 1
    fi
    if ! verify_before_restore "$backup_target"; then
        msg_err "恢复已取消：备份点未通过完整性检查"
        return 1
    fi

    # 恢复前先备份当前数据
    local pre_restore_backup
    pre_restore_backup="$BACKUP_ROOT/$username/pre_restore_$(date +%Y%m%d_%H%M%S)"
    msg_step "先备份当前数据到: $pre_restore_backup"
    if ! priv_mkdir -p "$pre_restore_backup"; then
        msg_err "恢复已取消：无法创建恢复前保护目录"
        return 1
    fi
    if ! priv_rsync -a "$user_home/" "$pre_restore_backup/"; then
        msg_err "恢复已取消：当前数据保护备份失败，未执行覆盖恢复"
        return 1
    fi

    local restore_src="$backup_target"
    local extract_stage=""
    if [[ -f "$backup_target" ]]; then
        extract_stage=$(mktemp -d) || {
            msg_err "无法创建临时解压目录"
            return 1
        }
        msg_step "正在解包高压缩归档 ($(_backup_detect_format "$backup_target"))..."
        if ! _backup_extract_archive "$backup_target" "$extract_stage"; then
            rm -rf -- "$extract_stage"
            msg_err "归档解压失败，恢复中止（当前数据完好）"
            return 1
        fi
        restore_src="$extract_stage"
    fi

    msg_step "开始恢复..."

    if priv_rsync -av --delete "$restore_src/" "$user_home/"; then
        [[ -n "$extract_stage" ]] && rm -rf -- "$extract_stage"
        # 修正所有权
        local user_uid user_gid
        user_uid=$(id -u "$username")
        user_gid=$(id -g "$username")
        if ! priv_chown -R "${user_uid}:${user_gid}" "$user_home"; then
            msg_err "文件已恢复，但所有权修复失败，请勿将此次恢复视为成功"
            return 1
        fi

        echo ""
        msg_ok "恢复完成"
        record_user_event "$username" "restore" "从 $backup_name 恢复"
        return 0
    else
        [[ -n "$extract_stage" ]] && rm -rf -- "$extract_stage"
        msg_err "恢复失败"
        return 1
    fi
}

# ============================================================
#  5. configure_backup_schedule  —— 配置定时备份
# ============================================================
configure_backup_schedule() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk timer.backup.install account "${1:-}" unknown _risk_impl_configure_backup_schedule "$@"
    else
        _risk_impl_configure_backup_schedule "$@"
    fi
}

_risk_impl_configure_backup_schedule() {
    local username="$1"
    local backup_hour="$2"

    if [[ -z "$username" ]]; then
        msg_err "用户名不能为空"
        return 1
    fi

    if [[ -z "$backup_hour" ]]; then
        msg_err "备份小时不能为空"
        msg_info "示例: 输入 2 表示每天凌晨2点备份"
        return 1
    fi

    if ! [[ "$backup_hour" =~ ^[0-9]+$ ]] || ((backup_hour < 0 || backup_hour > 23)); then
        msg_err "小时必须是 0-23 之间的数字"
        return 1
    fi

    if ! id "$username" &>/dev/null; then
        msg_err "用户 ${C_BOLD}$username${C_RESET} 不存在"
        return 1
    fi

    local user_home
    user_home=$(get_user_home "$username")

    local cron_expr="0 $backup_hour * * *"
    local script_dir_target="/usr/local/bin"
    local script_path="${script_dir_target}/backup_user_${username}.sh"
    local schedule_log_dir="${LOG_DIR:-/var/log/user_manager}"
    local retention_days="${BACKUP_RETENTION_DAYS:-7}"
    local min_keep="${BACKUP_MIN_KEEP:-3}"
    local effective_fmt
    effective_fmt=$(_backup_resolve_effective_format "${BACKUP_FORMAT:-zstd}")

    # 路径穿越防护：脚本路径规范化后必须位于 script_dir_target 下
    local canonical
    canonical=$(realpath -m -- "$script_path")
    case "$canonical" in
    "$script_dir_target"/*) ;;
    *)
        msg_err "安全拒绝: 脚本路径不在 $script_dir_target 下: $script_path"
        return 1
        ;;
    esac

    # 将 SCRIPT_DIR 在此处展开为绝对路径嵌入脚本
    local abs_script_dir="$SCRIPT_DIR"

    draw_header "配置定时备份 — $username"
    draw_info_card "备份时间:" "每天 ${backup_hour}:00"
    draw_info_card "备份策略:" "高压缩独立快照 ($effective_fmt) + SHA256"
    draw_info_card "脚本路径:" "$script_path"
    echo ""

    # 预生成全局排除文件供 cron 脚本使用
    local global_exclude_file="$BACKUP_ROOT/.excludes/backup_excludes.txt"
    priv_mkdir -p "$(dirname "$global_exclude_file")"
    if ! generate_exclude_file "$global_exclude_file" >/dev/null; then
        msg_warn "排除文件生成失败，备份将不排除文件"
    fi

    msg_step "创建备份脚本: $script_path"

    # 生成备份脚本 —— 所有路径使用绝对值直接嵌入，带 flock 防重入、高压缩归档与校验文件生成
    local script_content
    script_content=$(
        cat <<GENEOF
#!/bin/bash
# 自动备份脚本 — $username
# 由用户管理系统生成于 $(date '+%Y-%m-%d %H:%M:%S')
# 备份策略：高压缩归档 ($effective_fmt) + SHA256 校验 + flock 防重入
# 数据保留：${retention_days}天（最少保留 ${min_keep} 份）

USER="$username"
BACKUP_ROOT="$BACKUP_ROOT"
USER_HOME="$user_home"
LOG_DIR="$schedule_log_dir"
MANAGER_DIR="$abs_script_dir"
BACKUP_FORMAT="$effective_fmt"
COMPRESS_LEVEL="${BACKUP_COMPRESS_LEVEL:-9}"
RETENTION_DAYS="$retention_days"
MIN_KEEP="$min_keep"

TIMESTAMP=\$(date +%Y%m%d_%H%M%S)

mkdir -p "\$LOG_DIR" "\$BACKUP_ROOT/\$USER" "\$BACKUP_ROOT/.locks" "\$BACKUP_ROOT/.checksums/\$USER"
LOG_FILE="\$LOG_DIR/backup_\${USER}.log"
LOCK_FILE="\$BACKUP_ROOT/.locks/backup_\${USER}.lock"

log_msg() { echo "[\$(date '+%Y-%m-%d %H:%M:%S')] \$*" >> "\$LOG_FILE"; }

if command -v flock >/dev/null 2>&1; then
    exec 9>"\$LOCK_FILE"
    if ! flock -n 9; then
        log_msg "检测到同用户备份任务仍在运行，跳过本次触发"
        exit 0
    fi
fi

# ── 确定工作目录与排除文件 ──
EXCLUDE_FILE="$BACKUP_ROOT/.excludes/backup_excludes.txt"
if [ ! -f "\$EXCLUDE_FILE" ]; then
    log_msg "排除文件缺失，跳过排除: \$EXCLUDE_FILE"
    EXCLUDE_FILE=""
fi

LINK_DEST_OPT=""
LAST_DIR=\$(find "\$BACKUP_ROOT/\$USER" -maxdepth 1 -type d \( -name 'inc_*' -o -name 'full_*' \) 2>/dev/null | sort -r | head -n1)
if [ "\$BACKUP_FORMAT" = "rsync" ] && [ -n "\$LAST_DIR" ] && [ -d "\$LAST_DIR" ]; then
    BACKUP_TYPE="incremental"
    BACKUP_TARGET="\$BACKUP_ROOT/\$USER/inc_\$TIMESTAMP"
    STAGE_DIR="\$BACKUP_TARGET"
    LINK_DEST_OPT="--link-dest=\$LAST_DIR"
else
    BACKUP_TYPE="full"
    case "\$BACKUP_FORMAT" in
        zstd)     EXT=".tar.zst" ;;
        squashfs) EXT=".sqfs" ;;
        cram)     EXT=".cramfs" ;;
        xz)       EXT=".tar.xz" ;;
        *)        EXT="" ;;
    esac
    if [ -n "\$EXT" ]; then
        BACKUP_TARGET="\$BACKUP_ROOT/\$USER/full_\${TIMESTAMP}\${EXT}"
        STAGE_DIR="\$BACKUP_ROOT/\$USER/.stage_\${TIMESTAMP}_\$\$"
    else
        BACKUP_TARGET="\$BACKUP_ROOT/\$USER/full_\${TIMESTAMP}"
        STAGE_DIR="\$BACKUP_TARGET"
    fi
fi

mkdir -p "\$STAGE_DIR"

RSYNC_ARGS=(-a --delete)
[ -n "\$EXCLUDE_FILE" ] && RSYNC_ARGS+=(--exclude-from="\$EXCLUDE_FILE")
[ -n "\$LINK_DEST_OPT" ] && RSYNC_ARGS+=("\$LINK_DEST_OPT")
rsync "\${RSYNC_ARGS[@]}" --stats "\$USER_HOME/" "\$STAGE_DIR/" >> "\$LOG_FILE" 2>&1
RC=\$?

if [ \$RC -ne 0 ]; then
    log_msg "备份失败: rsync 退出码 \$RC"
    rm -rf "\$STAGE_DIR"
    exit \$RC
fi

if [ "\$STAGE_DIR" != "\$BACKUP_TARGET" ]; then
    TMP_ARC="\${BACKUP_TARGET}.tmp.\$\$"
    case "\$BACKUP_FORMAT" in
        zstd)
            tar --numeric-owner -cf - -C "\$STAGE_DIR" . | zstd -T0 "-\${COMPRESS_LEVEL}" -q -f -o "\$TMP_ARC"
            RC=\$?
            ;;
        squashfs)
            mksquashfs "\$STAGE_DIR" "\$TMP_ARC" -comp zstd -noappend -quiet 2>/dev/null ||
                mksquashfs "\$STAGE_DIR" "\$TMP_ARC" -noappend -quiet
            RC=\$?
            ;;
        cram)
            mkfs.cramfs "\$STAGE_DIR" "\$TMP_ARC"
            RC=\$?
            ;;
        xz)
            tar --numeric-owner -cf - -C "\$STAGE_DIR" . | xz -T0 -6 -q > "\$TMP_ARC"
            RC=\$?
            ;;
    esac
    rm -rf "\$STAGE_DIR"
    if [ \$RC -eq 0 ] && [ -s "\$TMP_ARC" ]; then
        mv -f "\$TMP_ARC" "\$BACKUP_TARGET"
    else
        rm -f "\$TMP_ARC"
        log_msg "备份压缩失败 (format=\$BACKUP_FORMAT rc=\$RC)"
        exit 1
    fi
fi

BACKUP_SIZE=\$(du -sh "\$BACKUP_TARGET" 2>/dev/null | cut -f1)
log_msg "备份成功 (格式: \$BACKUP_FORMAT, 类型: \$BACKUP_TYPE, 大小: \$BACKUP_SIZE)"

# ── 自动生成校验清单（与 restore_user_backup 强校验契约一致） ──
CS_FILE="\$BACKUP_ROOT/.checksums/\$USER/\$(basename "\$BACKUP_TARGET").sha256"
if [ -f "\$BACKUP_TARGET" ]; then
    (cd "\$BACKUP_ROOT/\$USER" && sha256sum "\$(basename "\$BACKUP_TARGET")") > "\${CS_FILE}.tmp.\$\$" && mv -f "\${CS_FILE}.tmp.\$\$" "\$CS_FILE"
elif [ -d "\$BACKUP_TARGET" ]; then
    (cd "\$BACKUP_TARGET" && find . -type f -exec sha256sum -- {} +) > "\${CS_FILE}.tmp.\$\$" && mv -f "\${CS_FILE}.tmp.\$\$" "\$CS_FILE"
fi
[ -f "\$CS_FILE" ] && log_msg "校验文件已生成: \$CS_FILE"

# ── 安全清理超期旧备份（最少保留 MIN_KEEP 个） ──
log_msg "开始清理旧备份..."
if [ -s "\$CS_FILE" ]; then
    mapfile -d '' -t ITEMS < <(find "\$BACKUP_ROOT/\$USER" -mindepth 1 -maxdepth 1 \\( -type d -o -type f \\) \\
        \\( -name 'full_*' -o -name 'inc_*' -o -name 'auto_*' \\) ! -name '*.sha256' ! -name '*.tmp*' ! -name '*.log' \\
        -printf '%T@ %p\\0' | sort -z -nr)
    IDX=0
    for row in "\${ITEMS[@]}"; do
        bitem="\${row#* }"
        IDX=\$((IDX + 1))
        [ "\$IDX" -gt "\$MIN_KEEP" ] || continue
        [ "\$bitem" != "\$BACKUP_TARGET" ] || continue
        [ -n "\$(find "\$bitem" -maxdepth 0 -mtime "+\$RETENTION_DAYS" -printf x)" ] || continue
        trusted=1
        for audit_code in "\$MANAGER_DIR/lib/high_risk_audit.sh" "\$MANAGER_DIR/lib/high_risk_audit.py"; do
            [ -f "\$audit_code" ] || { trusted=0; break; }
            while [ "\$audit_code" != / ]; do
                if [ -L "\$audit_code" ] || [ "\$(stat -c %u -- "\$audit_code" 2>/dev/null)" != 0 ] ||
                    [ -n "\$(find "\$audit_code" -maxdepth 0 -perm /022 -printf x 2>/dev/null)" ]; then
                    trusted=0
                    break
                fi
                audit_code=\$(dirname -- "\$audit_code")
            done
        done
        if [ "\$trusted" != 1 ]; then
            log_msg "无法信任审计程序路径；保留历史备份，不执行自动清理"
            break
        fi
        source "\$MANAGER_DIR/lib/high_risk_audit.sh"
        if declare -F audit_run_risk >/dev/null && audit_run_risk backup.purge.item path "\$bitem" automation rm -rf -- "\$bitem"; then
            rm -f -- "\$BACKUP_ROOT/.checksums/\$USER/\$(basename "\$bitem").sha256"
            log_msg "已按保留策略清理旧备份: \$bitem"
        else
            log_msg "旧备份清理失败: \$bitem"
        fi
    done
else
    log_msg "校验清单缺失或为空，本次跳过历史备份自动清理"
fi

# ── 日志轮转（超过10MB） ──
if [ -f "\$LOG_FILE" ]; then
    LOG_SIZE=\$(stat -c%s "\$LOG_FILE" 2>/dev/null || echo 0)
    if [ "\$LOG_SIZE" -gt 10485760 ]; then
        mv "\$LOG_FILE" "\$LOG_FILE.\$(date +%Y%m%d_%H%M%S)"
        touch "\$LOG_FILE"
        log_msg "日志文件已轮转"
    fi
fi
GENEOF
    )

    # 写入脚本
    if printf '%s' "$script_content" | write_privileged_text_file "$script_path" "0755" "root:root"; then
        priv_chmod +x "$script_path"
        msg_ok "备份脚本创建成功"
    else
        msg_err "创建备份脚本失败"
        return 1
    fi

    # 添加到 root 的 crontab（先移除旧条目）
    msg_step "配置定时任务..."
    local cron_line="$cron_expr $script_path"

    if set_root_crontab_script_line "$script_path" "$cron_line"; then
        echo ""
        msg_ok "定时备份任务配置成功"
        draw_info_card "备份时间:" "每天 ${backup_hour}:00"
        draw_info_card "备份策略:" "高压缩归档 ($effective_fmt) + SHA256"
        draw_info_card "数据保留:" "${retention_days}天（至少保留 ${min_keep} 份）"
        draw_info_card "日志位置:" "${schedule_log_dir}/backup_${username}.log"
        record_user_event "$username" "schedule_backup" "配置定时备份: 每天${backup_hour}点 ($effective_fmt)"
        return 0
    else
        msg_err "配置定时备份失败"
        return 1
    fi
}

# ============================================================
# Preview retention using actual mtimes, not lexicographic names. The selected
# entries are only known direct backup children; data/log/partial/symlink ignored.
_backup_retention_rows() {
    find "$1" -mindepth 1 -maxdepth 1 \( -type d -o -type f \) \
        \( -name 'full_*' -o -name 'inc_*' -o -name 'auto_*' \) ! -name '*.sha256' ! -name '*.tmp*' ! -name '*.log' \
        -printf '%T@ %p\0' | sort -z -nr
}

backup_retention_preview() {
    local dir="$1" days="$2" keep="$3" base row stamp path size count=0 total=0
    days=$(_backup_core_bounded_uint "$days" 36500) || return 2
    keep=$(_backup_core_bounded_uint "$keep" 1000) || return 2
    [[ -n "$dir" && -d "$dir" && -r "$dir" && -x "$dir" && ! -L "$dir" ]] || {
        printf '无法读取指定的备份目录\n' >&2
        return 1
    }
    base=$(realpath -e -- "$dir") || return 1
    [[ "$base" != / && "$base" != /home && "$base" != /mnt ]] || return 2
    printf '备份位置: %s\n仅预览自动清理范围（full_/inc_/auto_）；不含恢复前副本或其他归档。保留最近 %s 份且保留 %s 天以内的数据；预览不删除。\n' "$base" "$keep" "$days"
    local -a rows=()
    mapfile -d '' -t rows < <(_backup_retention_rows "$base")
    for row in "${rows[@]}"; do
        stamp="${row%% *}"
        path="${row#* }"
        count=$((count + 1))
        if ((count <= keep)); then continue; fi
        # Find -mtime +N retains completed N-day intervals.
        if [[ -z $(find "$path" -maxdepth 0 -mtime "+$days" -printf x) ]]; then continue; fi
        size=$(du -s -B1 -- "$path" 2>/dev/null | cut -f1) || size=unknown
        if [[ "$size" =~ ^[0-9]+$ ]]; then total=$((total + size)); fi
        printf '候选: %q  已分配字节=%s  时间=%s\n' "$path" "$size" "${stamp%%.*}"
    done
    local unmanaged
    unmanaged=$(find "$base" -mindepth 1 -maxdepth 1 -type f \
        ! -name 'full_*' ! -name 'inc_*' ! -name 'auto_*' ! -name '.*' ! -name '*.tmp*' \
        \( -name '*.tar.zst' -o -name '*.tar.xz' -o -name '*.sqfs' -o -name '*.cramfs' \) -printf x | wc -c)
    printf '自动策略未覆盖的归档: %d 份（不计入候选、不自动删除）。\n' "$unmanaged"
    printf '快照总数: %s；候选占用上限估算: %s 字节（硬链接/共享块会降低实际释放量）。\n' "$count" "$total"
}

# 13. _safe_cleanup_backups - 安全清理旧备份
# ============================================================
_safe_cleanup_backups() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk backup.purge path "${1:-}" unknown _risk_impl__safe_cleanup_backups "$@"
    else
        _risk_impl__safe_cleanup_backups "$@"
    fi
}

_risk_impl__safe_cleanup_backups() {
    local user_backup_dir="$1"
    local retention_days="${2-${BACKUP_RETENTION_DAYS:-7}}"
    local min_keep="${3-${BACKUP_MIN_KEEP:-3}}"

    # These values reach find's -mtime argument and Bash arithmetic below.
    # Parse only bounded decimal strings, normalize leading zeroes, and reject
    # invalid explicit arguments before either consumer can interpret them.
    local normalized
    if ! normalized=$(_backup_core_bounded_uint "$retention_days" 36500); then
        msg_err "安全拒绝: retention_days 必须是 0 到 36500 的十进制整数"
        return 1
    fi
    retention_days="$normalized"
    if ! normalized=$(_backup_core_bounded_uint "$min_keep" 1000); then
        msg_err "安全拒绝: min_keep 必须是 0 到 1000 的十进制整数"
        return 1
    fi
    min_keep="$normalized"

    [[ -z "$user_backup_dir" ]] && return 1
    [[ ! -d "$user_backup_dir" ]] && return 2

    # 路径穿越防护：规范化后必须位于 BACKUP_ROOT 下
    local canonical
    canonical=$(realpath -m -- "$user_backup_dir")
    case "$canonical" in
    "$BACKUP_ROOT"/*) ;;
    *)
        msg_err "安全拒绝: 备份清理路径不在 BACKUP_ROOT 下: $user_backup_dir"
        return 1
        ;;
    esac

    local -a rows=() cleanup_rows=()
    local row backup_index=0 candidate
    mapfile -d '' -t rows < <(_backup_retention_rows "$canonical")
    for row in "${rows[@]}"; do
        candidate="${row#* }"
        backup_index=$((backup_index + 1))
        if ((backup_index <= min_keep)); then continue; fi
        [[ -n $(find "$candidate" -maxdepth 0 -mtime "+$retention_days" -printf x) ]] || continue
        cleanup_rows+=("$candidate")
    done

    local cleaned=0 freed=0 owner_uname failed=0
    owner_uname=$(basename "$user_backup_dir")
    local backup_item
    for backup_item in "${cleanup_rows[@]}"; do
        local bsize
        bsize=$(du -sb "$backup_item" 2>/dev/null | cut -f1)
        local removed=0
        if declare -F audit_run_risk >/dev/null; then
            audit_run_risk backup.purge.item path "$backup_item" automation rm -rf -- "$backup_item" 2>/dev/null || removed=$?
        else
            rm -rf -- "$backup_item" 2>/dev/null || removed=$?
        fi
        if ((removed == 0)); then
            freed=$((freed + ${bsize:-0}))
            rm -f -- "${CHECKSUM_DIR:-$BACKUP_ROOT/.checksums}/$owner_uname/$(basename "$backup_item")${CHECKSUM_SUFFIX:-.sha256}" 2>/dev/null || true
            ((cleaned += 1))
        else
            failed=$((failed + 1))
        fi
    done

    if ((cleaned > 0)); then
        msg_ok "清理旧备份: $cleaned 个, 释放 $(bytes_to_human "$freed")"
    fi
    if ((failed)); then
        msg_warn "有 $failed 个备份未成功清理，保留现场并请人工核查"
        if [[ -v risk_result ]] && ((cleaned)); then risk_result=PARTIAL; fi
        return 1
    fi
    return 0
}

# Print a canonical unsigned decimal integer only when it is within max_value.
# The input is never evaluated as arithmetic; its length is capped before any
# comparison, and max_value is a fixed internal literal at each call site.
_backup_core_bounded_uint() {
    local value="$1" max_value="$2"
    local LC_ALL=C

    [[ "$value" =~ ^[0-9]{1,20}$ ]] || return 1
    while [[ ${#value} -gt 1 && "${value:0:1}" == 0 ]]; do
        value="${value#0}"
    done

    if ((${#value} > ${#max_value})) || {
        ((${#value} == ${#max_value})) && [[ "$value" > "$max_value" ]]
    }; then
        return 1
    fi

    printf '%s' "$value"
}

# ============================================================
# 14. update_backup_index - 更新备份元数据索引
# ============================================================
update_backup_index() {
    local username="$1"
    local backup_type="$2"
    local backup_target="$3"
    local depends_on="${4:-}"

    [[ -z "$username" || -z "$backup_type" || -z "$backup_target" ]] && return 1
    [[ -d "$backup_target" || -f "$backup_target" ]] || return 1

    local index_file="$BACKUP_ROOT/$username/.backup_index.json"

    # 路径穿越防护：索引路径规范化后必须位于 BACKUP_ROOT 下
    local canonical
    canonical=$(realpath -m -- "$index_file")
    case "$canonical" in
    "$BACKUP_ROOT"/*) ;;
    *)
        msg_err "安全拒绝: 索引路径不在 BACKUP_ROOT 下: $index_file"
        return 1
        ;;
    esac

    local backup_id bformat
    backup_id=$(basename "$backup_target")
    bformat=$(_backup_detect_format "$backup_target")
    local timestamp
    timestamp=$(date -Iseconds)
    local bsize
    bsize=$(du -sb "$backup_target" 2>/dev/null | cut -f1)
    bsize=${bsize:-0}

    local checksum_status="none"
    local checksum_file="${CHECKSUM_DIR:-$BACKUP_ROOT/.checksums}/$username/${backup_id}${CHECKSUM_SUFFIX:-.sha256}"
    [[ -f "$checksum_file" ]] && checksum_status="generated"

    local depends_basename="" entry tmp_file
    [[ -z "$depends_on" ]] || depends_basename=$(basename "$depends_on")
    command -v jq >/dev/null || return 1
    entry=$(jq -n --arg id "$backup_id" --arg type "$backup_type" --arg fmt "$bformat" \
        --arg ts "$timestamp" --arg cs "$checksum_status" --arg dep "$depends_basename" --argjson size "$bsize" \
        '{id:$id,type:$type,format:$fmt,timestamp:$ts,depends_on:(if $dep == "" then null else $dep end),size:$size,checksum:$cs}') || return 1
    tmp_file=$(mktemp -- "${index_file}.tmp.XXXXXX") || return 1
    if [[ -e "$index_file" ]]; then
        if [[ -L "$index_file" || ! -f "$index_file" ]] || ! jq -e --argjson entry "$entry" \
            'select(type=="object" and (.backups|type)=="array")|.backups += [$entry] | .backups |= sort_by(.timestamp) | .last_updated = now' \
            "$index_file" >"$tmp_file"; then
            rm -f -- "$tmp_file"
            return 1
        fi
    elif ! jq -n --arg user "$username" --argjson entry "$entry" \
        '{username:$user, backups:[$entry], last_updated:now}' >"$tmp_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi
    if ! mv -fT -- "$tmp_file" "$index_file"; then
        rm -f -- "$tmp_file"
        return 1
    fi
    return 0
}

# ============================================================
# 15. show_backup_chain - 显示备份链路
# ============================================================
show_backup_chain() {
    local username="$1"

    [[ -z "$username" ]] && {
        msg_err "用户名不能为空"
        return 1
    }

    local index_file="$BACKUP_ROOT/$username/.backup_index.json"

    draw_header "备份链路 — $username"

    if [[ ! -f "$index_file" ]]; then
        msg_info "没有备份索引数据"
        return 0
    fi

    if ! command -v jq &>/dev/null; then
        msg_warn "jq 未安装，无法解析备份索引"
        return 1
    fi

    local backup_count
    backup_count=$(jq '.backups | length' "$index_file" 2>/dev/null)
    if [[ -z "$backup_count" || "$backup_count" -eq 0 ]]; then
        msg_info "索引中没有备份记录"
        return 0
    fi

    printf "  ${C_DIM}%-28s %-10s %-8s %-10s %s${C_RESET}\n" "备份ID" "类型" "大小" "校验" "依赖"
    draw_line 75

    local i
    for ((i = 0; i < backup_count; i++)); do
        local bid btype bsize bcs bdep
        bid=$(jq -r ".backups[$i].id" "$index_file")
        btype=$(jq -r ".backups[$i].type" "$index_file")
        bsize=$(jq -r ".backups[$i].size" "$index_file")
        bsize=$(bytes_to_human "${bsize:-0}")
        bcs=$(jq -r ".backups[$i].checksum" "$index_file")
        bdep=$(jq -r ".backups[$i].depends_on // \"-\"" "$index_file")

        local color="$C_RESET"
        [[ "$btype" == "full" ]] && color="$C_BGREEN"
        [[ "$btype" == "incremental" ]] && color="$C_RESET"
        [[ "$btype" == "batch" ]] && color="$C_RESET"

        printf "  ${color}%-28s${C_RESET} %-10s %-8s %-10s ${C_DIM}%s${C_RESET}\n" \
            "$bid" "$btype" "$bsize" "$bcs" "$bdep"
    done

    echo ""
    msg_ok "共 ${C_BOLD}$backup_count${C_RESET} 个备份记录"
    return 0
}

# ============================================================
#  6. remove_backup_schedule  —— 移除定时备份
# ============================================================
remove_backup_schedule() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk timer.backup.remove account "${1:-}" unknown _risk_impl_remove_backup_schedule "$@"
    else
        _risk_impl_remove_backup_schedule "$@"
    fi
}

_risk_impl_remove_backup_schedule() {
    local username="$1"

    if [[ -z "$username" ]]; then
        msg_err "用户名不能为空"
        return 1
    fi

    local script_path="/usr/local/bin/backup_user_${username}.sh"

    # 路径穿越防护：脚本路径规范化后必须位于 /usr/local/bin 下
    local canonical
    canonical=$(realpath -m -- "$script_path")
    case "$canonical" in
    "/usr/local/bin"/*) ;;
    *)
        msg_err "安全拒绝: 脚本路径不在 /usr/local/bin 下: $script_path"
        return 1
        ;;
    esac

    draw_header "移除定时备份 — $username"

    msg_step "移除定时备份任务..."

    # 从 crontab 移除
    if ! rewrite_root_crontab_without_literal "$script_path"; then
        msg_err "无法更新管理员定时任务；未删除对应脚本"
        return 1
    fi

    # 删除备份脚本
    if [[ -f "$script_path" ]]; then
        priv_rm -f "$script_path" || {
            msg_err "定时条目已移除，但未能移除脚本"
            return 1
        }
        msg_ok "已删除备份脚本: $script_path"
    fi

    msg_ok "定时备份任务已移除"
    record_user_event "$username" "remove_schedule" "移除定时备份"
    return 0
}

# ============================================================
#  7. show_backup_schedules  —— 显示所有定时备份任务
# ============================================================
show_backup_schedules() {
    draw_header "定时备份任务"

    printf "  ${C_DIM}%-14s %-28s %s${C_RESET}\n" "计划时间" "脚本" "用户"
    draw_line 60

    local has_tasks=0
    while IFS= read -r line; do
        if [[ "$line" =~ backup_user_(.*)\.sh ]]; then
            local sched_user="${BASH_REMATCH[1]}"
            local cron_time
            cron_time=$(echo "$line" | awk '{print $1, $2, $3, $4, $5}')
            local sched_script
            sched_script=$(echo "$line" | awk '{print $6}')

            printf "  ${C_RESET}%-14s${C_RESET} %-28s ${C_BOLD}%s${C_RESET}\n" \
                "$cron_time" "$sched_script" "$sched_user"
            has_tasks=1
        fi
    done < <(read_root_crontab)

    echo ""
    if [[ $has_tasks -eq 0 ]]; then
        msg_info "没有配置定时备份任务"
    fi
}

# 排除模式管理已统一迁移至 lib/backup_excludes.sh
# 参见: get_base_exclude_patterns / get_bio_exclude_patterns / build_rsync_exclude_args

# ============================================================
#  9. backup_all_users  —— 批量备份（安全，无 eval）
# ============================================================
backup_all_users() {
    draw_header "一键备份所有用户数据"

    # 获取托管用户
    local -a all_users=()
    while IFS= read -r username; do
        [[ -z "$username" ]] && continue
        all_users+=("$username")
    done < <(get_managed_usernames)

    if [[ ${#all_users[@]} -eq 0 ]]; then
        msg_warn "没有找到托管用户"
        return 0
    fi

    local backup_batch_id
    backup_batch_id=$(date +%Y%m%d_%H%M%S)
    local batch_dir="$BACKUP_ROOT/batch_${backup_batch_id}"

    draw_info_card "批次ID:" "$backup_batch_id"
    draw_info_card "用户数:" "${#all_users[@]}"
    draw_info_card "批次目录:" "$batch_dir"
    echo ""

    print_exclude_summary
    echo ""

    if ! confirm_action "确认开始备份？"; then
        msg_info "已取消备份操作"
        return 0
    fi

    if ! priv_mkdir -p "$batch_dir"; then
        msg_err "无法创建批次目录: $batch_dir"
        return 1
    fi

    # 创建批次日志
    local batch_log="$batch_dir/backup_batch.log"
    {
        echo "========================================="
        echo "批量备份日志 — 批次 $backup_batch_id"
        echo "开始时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "用户数量: ${#all_users[@]}"
        echo "========================================="
        echo ""
    } | write_privileged_text_file "$batch_log" "0644" "root:root"

    # 预先构建排除数组（所有用户共用）
    local -a exclude_args=()
    build_rsync_exclude_args exclude_args

    local total=${#all_users[@]}
    local current=0
    local success_count=0 failed_count=0 total_bytes=0
    local -a failed_users=()

    for username in "${all_users[@]}"; do
        ((current += 1))
        echo ""
        msg_step "[${C_RESET}${current}${C_RESET}/${C_BOLD}${total}${C_RESET}] 备份用户: ${C_BOLD}$username${C_RESET}"

        # 检查用户存在
        if ! id "$username" &>/dev/null; then
            msg_warn "  用户不存在，跳过"
            echo "[$current/$total] $username — 跳过: 用户不存在" | priv_tee -a "$batch_log" >/dev/null
            ((failed_count += 1))
            failed_users+=("$username")
            continue
        fi

        # 获取主目录
        local user_home
        user_home=$(get_user_home "$username")
        if [[ -z "$user_home" || ! -d "$user_home" ]]; then
            msg_warn "  无法获取主目录，跳过"
            echo "[$current/$total] $username — 跳过: 无法获取主目录" | priv_tee -a "$batch_log" >/dev/null
            ((failed_count += 1))
            failed_users+=("$username")
            continue
        fi

        local effective_fmt ext user_backup_target stage_dir
        effective_fmt=$(_backup_resolve_effective_format "${BACKUP_FORMAT:-zstd}")
        ext=$(_backup_archive_ext "$effective_fmt")
        if [[ "$effective_fmt" == "rsync" ]]; then
            user_backup_target="$batch_dir/$username"
            stage_dir="$user_backup_target"
        else
            user_backup_target="$batch_dir/${username}${ext}"
            stage_dir="$batch_dir/.stage_${username}_$$"
        fi

        if ! priv_mkdir -p "$stage_dir"; then
            msg_err "  创建备份目录失败"
            echo "[$current/$total] $username — 失败: 无法创建备份目录" | priv_tee -a "$batch_log" >/dev/null
            ((failed_count += 1))
            failed_users+=("$username")
            continue
        fi

        # 查找该用户最近的目录备份用于增量加速
        local last_user_backup=""
        if [[ -d "$BACKUP_ROOT/$username" ]]; then
            last_user_backup=$(find "$BACKUP_ROOT/$username" -maxdepth 1 -type d \
                \( -name 'inc_*' -o -name 'full_*' -o -name '2*' \) 2>/dev/null | sort -r | head -n1)
        fi

        # 构建完整 rsync 参数（不使用 eval）
        local -a rsync_args=(-a --delete)
        if [[ -n "$last_user_backup" && -d "$last_user_backup" ]]; then
            rsync_args+=(--link-dest="$last_user_backup")
            msg_info "  参考增量基准 (基于 $(basename "$last_user_backup"))"
        else
            msg_info "  全量快照 ($effective_fmt)"
        fi
        rsync_args+=("${exclude_args[@]}")
        rsync_args+=("$user_home/" "$stage_dir/")

        local backup_start
        backup_start=$(date +%s)

        msg_info "  正在备份..."

        if priv_rsync "${rsync_args[@]}" >>"$batch_log" 2>&1; then
            if [[ "$effective_fmt" != "rsync" ]]; then
                if ! _backup_compress_dir "$stage_dir" "$user_backup_target" "$effective_fmt"; then
                    priv_rm -rf "$stage_dir"
                    rm -f -- "$user_backup_target" 2>/dev/null || true
                    msg_err "  归档压缩失败 ($effective_fmt)"
                    echo "[$current/$total] $username — 失败: 压缩失败 ($effective_fmt)" |
                        priv_tee -a "$batch_log" >/dev/null
                    ((failed_count += 1))
                    failed_users+=("$username")
                    continue
                fi
                priv_rm -rf "$stage_dir"
            fi

            local backup_end elapsed bsize bsize_bytes
            backup_end=$(date +%s)
            elapsed=$((backup_end - backup_start))
            bsize=$(priv_du -sh "$user_backup_target" 2>/dev/null | cut -f1)
            bsize_bytes=$(priv_du -sb "$user_backup_target" 2>/dev/null | cut -f1)
            bsize_bytes=${bsize_bytes:-0}

            if declare -f auto_checksum_after_backup &>/dev/null; then
                auto_checksum_after_backup "$user_backup_target" "$username" >/dev/null 2>&1 || true
            fi

            msg_ok "  备份完成 ${C_DIM}(格式: ${effective_fmt}, 大小: ${bsize}, 耗时: ${elapsed}s)${C_RESET}"
            echo "[$current/$total] $username — 成功 (格式: $effective_fmt, 大小: $bsize, 耗时: ${elapsed}s)" |
                priv_tee -a "$batch_log" >/dev/null

            ((success_count += 1))
            total_bytes=$((total_bytes + bsize_bytes))
            # 更新备份索引
            update_backup_index "$username" "batch" "$user_backup_target" "${last_user_backup:-}"
        else
            priv_rm -rf "$stage_dir"
            msg_err "  备份失败"
            echo "[$current/$total] $username — 失败: rsync 执行错误" |
                priv_tee -a "$batch_log" >/dev/null
            ((failed_count += 1))
            failed_users+=("$username")
        fi
    done

    # ── 汇总报告 ──
    echo ""
    draw_header "备份完成汇总"

    local total_human
    total_human=$(bytes_to_human "$total_bytes")

    draw_info_card "批次ID:" "$backup_batch_id"
    draw_info_card "成功:" "${C_BGREEN}${success_count}${C_RESET} / ${total}"
    if [[ $failed_count -gt 0 ]]; then
        draw_info_card "失败:" "${C_BRED}${failed_count}${C_RESET} / ${total}"
        for u in "${failed_users[@]}"; do
            draw_info_card "" "${C_RED}• $u${C_RESET}"
        done
    fi
    draw_info_card "总大小:" "$total_human"
    draw_info_card "备份位置:" "$batch_dir"
    draw_info_card "详细日志:" "$batch_log"

    # 写入日志尾部
    {
        echo ""
        echo "========================================="
        echo "汇总: 成功 $success_count, 失败 $failed_count, 总大小 $total_human"
        echo "完成时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "========================================="
    } | priv_tee -a "$batch_log" >/dev/null

    record_user_event "system" "batch_backup" "批量备份: 成功${success_count}, 失败${failed_count}"
    ((failed_count == 0))
}

# ============================================================
#  10. backup_all_users_parallel  —— 并行备份（修复路径问题）
# ============================================================
backup_all_users_parallel() {
    local parallel_jobs="${1:-4}"

    draw_header "并行备份所有用户数据"
    draw_info_card "并行度:" "$parallel_jobs"

    # 获取托管用户
    local -a all_users=()
    while IFS= read -r username; do
        [[ -z "$username" ]] && continue
        all_users+=("$username")
    done < <(get_managed_usernames)

    if [[ ${#all_users[@]} -eq 0 ]]; then
        msg_warn "没有找到托管用户"
        return 0
    fi

    draw_info_card "用户总数:" "${#all_users[@]}"
    echo ""

    if ! confirm_action "确认开始并行备份？"; then
        msg_info "已取消备份操作"
        return 0
    fi

    local backup_batch_id
    backup_batch_id=$(date +%Y%m%d_%H%M%S)
    local batch_dir="$BACKUP_ROOT/batch_${backup_batch_id}"
    local batch_log="$batch_dir/backup_batch_parallel.log"
    local results_dir
    results_dir=$(mktemp -d) || {
        msg_err "无法创建临时目录"
        return 1
    }

    priv_mkdir -p "$batch_dir" || {
        rm -rf "$results_dir"
        return 1
    }

    echo "并行备份开始: $(date '+%Y-%m-%d %H:%M:%S'), 并行度: $parallel_jobs" |
        write_privileged_text_file "$batch_log" "0644" "root:root"

    # ── 生成排除列表临时文件 ──
    local exclude_file
    exclude_file=$(generate_exclude_file) || {
        rm -rf "$results_dir"
        msg_err "无法生成排除文件"
        return 1
    }
    register_exclude_temp_file "$exclude_file"

    # ── 生成并行备份子脚本（嵌入绝对路径，不用 sed 替换） ──
    local backup_script
    backup_script=$(mktemp /tmp/backup_parallel_XXXXXX.sh) || {
        rm -rf "$results_dir"
        rm -f "$exclude_file"
        msg_err "无法创建临时脚本"
        return 1
    }

    # ── 注册临时文件清理 ──
    trap '_cleanup_exclude_temp_files; rm -f "$backup_script"; rm -rf "$results_dir"' EXIT INT TERM

    local effective_fmt
    effective_fmt=$(_backup_resolve_effective_format "${BACKUP_FORMAT:-zstd}")

    cat >"$backup_script" <<PEOF
#!/bin/bash
# 并行备份子任务脚本 — 自动生成
# 所有路径已嵌入为绝对路径，无需 sed 替换

BACKUP_ROOT="$BACKUP_ROOT"
BACKUP_FORMAT="$effective_fmt"
COMPRESS_LEVEL="${BACKUP_COMPRESS_LEVEL:-9}"
BACKUP_AUTO_VERIFY="${BACKUP_AUTO_VERIFY:-true}"
CHECKSUM_DIR="${CHECKSUM_DIR:-$BACKUP_ROOT/.checksums}"
EXCLUDE_FILE="$exclude_file"
BATCH_DIR="$batch_dir"
BATCH_NAME=\$(basename "$batch_dir")
BATCH_LOG="$batch_log"
RESULTS_DIR="$results_dir"

username="\$1"

if ! id "\$username" &>/dev/null; then
    echo "SKIP \$username: 用户不存在"
    echo "SKIP" > "\$RESULTS_DIR/\$username"
    exit 0
fi

user_home=\$(getent passwd "\$username" | cut -d: -f6)
if [[ -z "\$user_home" || ! -d "\$user_home" ]]; then
    echo "SKIP \$username: 主目录不存在"
    echo "SKIP" > "\$RESULTS_DIR/\$username"
    exit 0
fi

case "\$BACKUP_FORMAT" in
    zstd)     ext=".tar.zst" ;;
    squashfs) ext=".sqfs" ;;
    cram)     ext=".cramfs" ;;
    xz)       ext=".tar.xz" ;;
    *)        ext="" ;;
esac

if [[ -n "\$ext" ]]; then
    user_backup_target="\$BATCH_DIR/\${username}\${ext}"
    stage_dir="\$BATCH_DIR/.stage_\${username}_\$\$"
else
    user_backup_target="\$BATCH_DIR/\$username"
    stage_dir="\$user_backup_target"
fi
mkdir -p "\$stage_dir"

# 查找该用户最近的目录备份用于增量加速
LINK_DEST_OPT=""
LAST_BACKUP=\$(find "\$BACKUP_ROOT/\$username" -maxdepth 1 -type d \( -name 'inc_*' -o -name 'full_*' -o -name '2*' \) 2>/dev/null | sort -r | head -n1)
if [[ -n "\$LAST_BACKUP" && -d "\$LAST_BACKUP" ]]; then
    LINK_DEST_OPT="--link-dest=\$LAST_BACKUP"
fi

start_ts=\$(date +%s)

RSYNC_ARGS=(-a --delete --exclude-from="\$EXCLUDE_FILE")
[[ -n "\$LINK_DEST_OPT" ]] && RSYNC_ARGS+=("\$LINK_DEST_OPT")
rsync "\${RSYNC_ARGS[@]}" "\$user_home/" "\$stage_dir/" >> "\$BATCH_LOG" 2>&1
rc=\$?

if [[ \$rc -eq 0 && "\$stage_dir" != "\$user_backup_target" ]]; then
    tmp_arc="\${user_backup_target}.tmp.\$\$"
    case "\$BACKUP_FORMAT" in
        zstd)
            tar --numeric-owner -cf - -C "\$stage_dir" . | zstd -T0 "-\${COMPRESS_LEVEL}" -q -f -o "\$tmp_arc"
            rc=\$?
            ;;
        squashfs)
            mksquashfs "\$stage_dir" "\$tmp_arc" -comp zstd -noappend -quiet 2>/dev/null ||
                mksquashfs "\$stage_dir" "\$tmp_arc" -noappend -quiet
            rc=\$?
            ;;
        cram)
            mkfs.cramfs "\$stage_dir" "\$tmp_arc"
            rc=\$?
            ;;
        xz)
            tar --numeric-owner -cf - -C "\$stage_dir" . | xz -T0 -6 -q > "\$tmp_arc"
            rc=\$?
            ;;
    esac
    rm -rf "\$stage_dir"
    if [[ \$rc -eq 0 && -s "\$tmp_arc" ]]; then
        mv -f "\$tmp_arc" "\$user_backup_target"
    else
        rm -f "\$tmp_arc"
        rc=1
    fi
fi

end_ts=\$(date +%s)
elapsed=\$((end_ts - start_ts))

if [[ \$rc -eq 0 ]]; then
    if [[ "\$BACKUP_AUTO_VERIFY" == "true" ]]; then
        mkdir -p "\$CHECKSUM_DIR/\$BATCH_NAME"
        cs_file="\$CHECKSUM_DIR/\$BATCH_NAME/\$(basename "\$user_backup_target").sha256"
        if [[ -f "\$user_backup_target" ]]; then
            (cd "\$BATCH_DIR" && sha256sum "\$(basename "\$user_backup_target")") > "\${cs_file}.tmp.\$\$" && mv -f "\${cs_file}.tmp.\$\$" "\$cs_file"
        else
            (cd "\$user_backup_target" && find . -type f -exec sha256sum -- {} +) > "\${cs_file}.tmp.\$\$" && mv -f "\${cs_file}.tmp.\$\$" "\$cs_file"
        fi
    fi
    bsize=\$(du -sh "\$user_backup_target" 2>/dev/null | cut -f1)
    echo "OK \$username (格式: \$BACKUP_FORMAT, 大小: \$bsize, 耗时: \${elapsed}s)"
    echo "OK \$bsize \${elapsed}s" > "\$RESULTS_DIR/\$username"
else
    rm -rf "\$stage_dir" 2>/dev/null || true
    echo "FAIL \$username (退出码: \$rc)"
    echo "FAIL \$rc" > "\$RESULTS_DIR/\$username"
fi
PEOF

    chmod +x "$backup_script"

    msg_step "开始并行备份..."
    echo ""

    # ── 使用 GNU parallel 或 xargs 执行 ──
    if command -v parallel &>/dev/null; then
        msg_info "使用 GNU parallel (并行度: $parallel_jobs)"
        printf '%s\n' "${all_users[@]}" |
            priv_parallel -j "$parallel_jobs" --line-buffer \
                bash "$backup_script" {} 2>&1 | while IFS= read -r line; do
            if [[ "$line" == OK* ]]; then
                msg_ok "  $line"
            elif [[ "$line" == FAIL* ]]; then
                msg_err "  $line"
            elif [[ "$line" == SKIP* ]]; then
                msg_warn "  $line"
            else
                msg_info "  $line"
            fi
        done
    else
        msg_info "使用 xargs -P (并行度: $parallel_jobs)"
        printf '%s\n' "${all_users[@]}" |
            priv_xargs -P "$parallel_jobs" -I {} \
                bash "$backup_script" {} 2>&1 | while IFS= read -r line; do
            if [[ "$line" == OK* ]]; then
                msg_ok "  $line"
            elif [[ "$line" == FAIL* ]]; then
                msg_err "  $line"
            elif [[ "$line" == SKIP* ]]; then
                msg_warn "  $line"
            else
                msg_info "  $line"
            fi
        done
    fi

    # ── 汇总结果 ──
    echo ""
    draw_header "并行备份汇总"

    local ok_count=0 fail_count=0 skip_count=0
    local -a fail_list=()
    for f in "$results_dir"/*; do
        [[ -f "$f" ]] || continue
        local uname
        uname=$(basename "$f")
        local status
        status=$(head -c4 "$f")
        case "$status" in
        OK*) ((ok_count += 1)) ;;
        FAIL)
            ((fail_count += 1))
            fail_list+=("$uname")
            ;;
        SKIP) ((skip_count += 1)) ;;
        esac
    done

    local batch_size
    batch_size=$(priv_du -sh "$batch_dir" 2>/dev/null | cut -f1)

    draw_info_card "批次ID:" "$backup_batch_id"
    draw_info_card "成功:" "${C_BGREEN}${ok_count}${C_RESET}"
    [[ $fail_count -gt 0 ]] && draw_info_card "失败:" "${C_BRED}${fail_count}${C_RESET}"
    [[ $skip_count -gt 0 ]] && draw_info_card "跳过:" "${C_RESET}${skip_count}${C_RESET}"
    if [[ ${#fail_list[@]} -gt 0 ]]; then
        for u in "${fail_list[@]}"; do
            draw_info_card "" "${C_RED}• $u${C_RESET}"
        done
    fi
    draw_info_card "总大小:" "${batch_size:-N/A}"
    draw_info_card "备份位置:" "$batch_dir"
    draw_info_card "详细日志:" "$batch_log"

    # 清理临时文件（trap 已注册，此处显式清理并重置 trap）
    trap - EXIT INT TERM
    rm -f "$backup_script" "$exclude_file"
    rm -rf "$results_dir"

    record_user_event "system" "batch_backup_parallel" "并行备份: 成功${ok_count}, 失败${fail_count} (并行度: $parallel_jobs)"
    ((fail_count == 0 && skip_count == 0))
}

# ============================================================
#  11. show_backup_batches  —— 显示批次备份历史
# ============================================================
show_backup_batches() {
    if [[ ! -d "$BACKUP_ROOT" ]]; then
        msg_info "备份目录不存在"
        return 0
    fi

    draw_header "批量备份记录"

    printf "  ${C_DIM}%-30s %-10s %s${C_RESET}\n" "批次ID" "用户数" "总大小"
    draw_line 55

    local found=0
    while IFS= read -r -d '' batch_dir; do
        local bname
        bname=$(basename "$batch_dir")
        local ucount
        ucount=$(find "$batch_dir" -maxdepth 1 \( -type d -o -type f \) ! -path "$batch_dir" ! -name '.*' ! -name '*.log' ! -name '*.sha256' 2>/dev/null | wc -l)
        local tsize
        tsize=$(priv_du -sh "$batch_dir" 2>/dev/null | cut -f1)

        printf "  ${C_RESET}%-30s${C_RESET} ${C_BOLD}%-10d${C_RESET} ${C_BGREEN}%s${C_RESET}\n" \
            "$bname" "$ucount" "$tsize"
        found=1
    done < <(find "$BACKUP_ROOT" -maxdepth 1 -type d -name 'batch_*' -print0 2>/dev/null | sort -rz)

    echo ""
    if [[ $found -eq 0 ]]; then
        msg_info "没有批量备份记录"
    fi
}

# ============================================================
#  12. restore_from_batch  —— 从批次备份恢复单个用户
# ============================================================
restore_from_batch() {
    if declare -F audit_run_risk >/dev/null; then
        audit_run_risk backup.restore.batch account "${2:-}" unknown _risk_impl_restore_from_batch "$@"
    else
        _risk_impl_restore_from_batch "$@"
    fi
}

_risk_impl_restore_from_batch() {
    local batch_id="$1"
    local username="$2"

    if [[ -z "$batch_id" || -z "$username" ]]; then
        msg_err "批次ID和用户名不能为空"
        return 1
    fi

    local batch_dir="$BACKUP_ROOT/batch_${batch_id}"
    local user_backup_target="$batch_dir/$username"
    if [[ ! -d "$user_backup_target" && ! -f "$user_backup_target" ]]; then
        local candidate_ext
        for candidate_ext in .tar.zst .sqfs .cramfs .tar.xz; do
            if [[ -f "${user_backup_target}${candidate_ext}" ]]; then
                user_backup_target="${user_backup_target}${candidate_ext}"
                break
            fi
        done
    fi

    # 路径穿越防护：规范化后必须位于 BACKUP_ROOT 下（覆盖 batch_id 与 username 拼接）
    local canonical
    canonical=$(realpath -m -- "$user_backup_target")
    case "$canonical" in
    "$BACKUP_ROOT"/*) ;;
    *)
        msg_err "安全拒绝: 备份路径不在 BACKUP_ROOT 下: $user_backup_target"
        return 1
        ;;
    esac

    if [[ ! -d "$user_backup_target" && ! -f "$user_backup_target" ]]; then
        msg_err "无法找到备份: ${C_BOLD}${batch_id}/${username}${C_RESET}"
        return 1
    fi

    if ! id "$username" &>/dev/null; then
        msg_err "用户 ${C_BOLD}$username${C_RESET} 不存在"
        return 1
    fi

    local user_home
    user_home=$(get_user_home "$username")
    if [[ -z "$user_home" ]]; then
        msg_err "无法获取用户主目录"
        return 1
    fi

    local bsize
    bsize=$(priv_du -sh "$user_backup_target" 2>/dev/null | cut -f1)

    draw_header "从批次恢复 — $username"
    draw_info_card "批次ID:" "$batch_id"
    draw_info_card "备份大小:" "$bsize"
    draw_info_card "备份来源:" "$user_backup_target"
    draw_info_card "恢复到:" "$user_home"
    echo ""

    msg_warn "此操作将覆盖用户 ${C_BOLD}$username${C_RESET} 的所有数据！"
    echo ""

    if ! confirm_action "确认要恢复吗？"; then
        msg_info "已取消恢复"
        if [[ -v risk_result ]]; then
            risk_result=CANCELLED
            risk_confirmation=cancelled
        fi
        return 0
    fi
    if [[ -v risk_confirmation ]]; then risk_confirmation=explicit; fi

    # 完整性强制校验（消除跳过 verify_before_restore 的漏洞）
    if ! declare -F verify_before_restore >/dev/null 2>&1; then
        msg_err "恢复已取消：备份校验模块未加载，禁止跳过安全检查"
        return 1
    fi
    if ! verify_before_restore "$user_backup_target"; then
        msg_err "恢复已取消：批次备份未通过完整性检查"
        return 1
    fi

    # 先备份当前数据（失败则中止）
    local pre_restore
    pre_restore="$BACKUP_ROOT/$username/pre_restore_$(date +%Y%m%d_%H%M%S)"
    msg_step "备份当前数据到: $pre_restore"
    if ! priv_mkdir -p "$pre_restore" || ! priv_rsync -a "$user_home/" "$pre_restore/"; then
        msg_err "恢复已取消：恢复前保护备份失败，未覆盖用户数据"
        return 1
    fi

    local restore_src="$user_backup_target"
    local extract_stage=""
    if [[ -f "$user_backup_target" ]]; then
        extract_stage=$(mktemp -d) || {
            msg_err "无法创建临时解压目录"
            return 1
        }
        msg_step "正在解压批次归档 ($(_backup_detect_format "$user_backup_target"))..."
        if ! _backup_extract_archive "$user_backup_target" "$extract_stage"; then
            rm -rf -- "$extract_stage"
            msg_err "批次归档解压失败"
            return 1
        fi
        restore_src="$extract_stage"
    fi

    # 执行恢复
    msg_step "开始恢复..."
    if priv_rsync -av --delete "$restore_src/" "$user_home/"; then
        [[ -n "$extract_stage" ]] && rm -rf -- "$extract_stage"
        local user_uid user_gid
        user_uid=$(id -u "$username")
        user_gid=$(id -g "$username")
        if ! priv_chown -R "${user_uid}:${user_gid}" "$user_home"; then
            msg_err "文件已恢复，但所有权修复失败"
            return 1
        fi

        echo ""
        msg_ok "恢复完成"
        record_user_event "$username" "restore_batch" "从批次 $batch_id 恢复"
        return 0
    else
        [[ -n "$extract_stage" ]] && rm -rf -- "$extract_stage"
        msg_err "恢复失败"
        return 1
    fi
}
