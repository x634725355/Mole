#!/bin/bash
# Mole - Touch ID command.
# Configures sudo with Touch ID.
# Guided toggle with safety checks.

set -euo pipefail

# Bash 3.2 cannot parse the UTF-8 source below under a legacy locale such as
# ja_JP.eucJP. Switch to UTF-8 before those lines are read.
if [[ -n "${LC_ALL:-}" ]]; then
    _mole_parse_locale="$LC_ALL"
elif [[ -n "${LC_CTYPE:-}" ]]; then
    _mole_parse_locale="$LC_CTYPE"
else
    _mole_parse_locale="${LANG:-}"
fi
case "$_mole_parse_locale" in
    "" | C | POSIX | *UTF-8* | *utf-8* | *utf8* | *UTF8*) ;;
    *) export LC_ALL=en_US.UTF-8 ;;
esac
unset _mole_parse_locale

# User state and installed tools must never run with inherited root privileges.
# Individual maintenance operations request administrator access themselves.
if [[ "$EUID" -eq 0 ]]; then
    printf '%s\n' '请不要用 sudo 运行 Mole；需要管理员权限时它会自行请求。' >&2
    exit 1
fi

# Determine script location and source common functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"

# Source common functions
# shellcheck source=../lib/core/common.sh
source "$LIB_DIR/core/common.sh"

# Set up global cleanup trap
trap cleanup_temp_files EXIT INT TERM

{
    IFS= read -r PAM_SUDO_FILE
    IFS= read -r PAM_SUDO_LOCAL_FILE
} < <(mole_pam_sudo_paths)
readonly PAM_SUDO_FILE
readonly PAM_SUDO_LOCAL_FILE
readonly PAM_TID_LINE="auth       sufficient     pam_tid.so"

secure_install_pam() {
    local src="$1" dst="$2"
    sudo install -m 444 -o root -g wheel "$src" "$dst" && rm -f "$src" # SAFE: mktemp staging file the caller created
}

# Strip pam_tid.so into an existing mktemp staging file; grep exits 1 when no
# lines remain, while an unopenable redirect outside the group yields 2.
_strip_pam_tid_to_file() {
    local src="$1" dst="$2" strip_rc=0
    { grep -v "pam_tid.so" "$src" || strip_rc=$?; } >| "$dst" || strip_rc=2
    if [[ $strip_rc -gt 1 ]]; then
        log_error "无法读取 $src"
        return 1
    fi
}

# Check if Touch ID is already configured
is_touchid_configured() {
    # Check sudo_local first
    if [[ -f "$PAM_SUDO_LOCAL_FILE" ]]; then
        mole_pam_enables_touchid "$PAM_SUDO_LOCAL_FILE" && return 0
    fi

    # Fallback to standard sudo file
    if [[ ! -f "$PAM_SUDO_FILE" ]]; then
        return 1
    fi
    mole_pam_enables_touchid "$PAM_SUDO_FILE"
}

# Check if system supports Touch ID
supports_touchid() {
    # Check if bioutil exists and has Touch ID capability
    if command -v bioutil &> /dev/null; then
        bioutil -r 2> /dev/null | grep "Touch ID" > /dev/null && return 0
    fi

    # Fallback: check if running on Apple Silicon or modern Intel Mac
    local arch
    arch=$(uname -m)
    if [[ "$arch" == "arm64" ]]; then
        return 0
    fi

    # For Intel Macs, check if it's 2018 or later (approximation)
    local model_year
    model_year=$(system_profiler SPHardwareDataType 2> /dev/null | grep "Model Identifier" | grep -o "[0-9]\{4\}" | head -1)
    if [[ -n "$model_year" ]] && [[ "$model_year" -ge 2018 ]]; then
        return 0
    fi

    return 1
}

touchid_dry_run_enabled() {
    [[ "${MOLE_DRY_RUN:-0}" == "1" ]]
}

# Show current Touch ID status
show_status() {
    if is_touchid_configured; then
        echo -e "${GREEN}${ICON_SUCCESS}${NC} sudo 已启用 Touch ID"
    else
        echo -e "${YELLOW}${ICON_WARNING}${NC} sudo 尚未配置 Touch ID"
    fi
}

# Enable Touch ID for sudo
enable_touchid() {
    # Cleanup trap handled by global EXIT trap
    local temp_file=""

    if touchid_dry_run_enabled; then
        if is_touchid_configured; then
            echo -e "${GREEN}${ICON_SUCCESS} Touch ID 已启用，无需更改${NC}"
        else
            echo -e "${GREEN}${ICON_SUCCESS} [预览] 将为 sudo 启用 Touch ID${NC}"
            echo -e "${GRAY}${ICON_REVIEW} 目标文件: ${PAM_SUDO_FILE} 和/或 ${PAM_SUDO_LOCAL_FILE}${NC}"
        fi
        return 0
    fi

    # First check if system supports Touch ID
    if ! supports_touchid; then
        log_warning "这台 Mac 可能不支持 Touch ID"
        read -rp "仍要继续吗？[y/N] " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}已取消${NC}"
            return 1
        fi
        echo ""
    fi

    # Check if we should use sudo_local (Sonoma+)
    if grep -q "sudo_local" "$PAM_SUDO_FILE"; then
        # Check if already correctly configured in sudo_local
        if [[ -f "$PAM_SUDO_LOCAL_FILE" ]] && mole_pam_enables_touchid "$PAM_SUDO_LOCAL_FILE"; then
            # It is in sudo_local, but let's check if it's ALSO in sudo (incomplete migration)
            if mole_pam_enables_touchid "$PAM_SUDO_FILE"; then
                # Clean up legacy config
                temp_file=$(create_temp_file)
                if _strip_pam_tid_to_file "$PAM_SUDO_FILE" "$temp_file" &&
                    secure_install_pam "$temp_file" "$PAM_SUDO_FILE" 2> /dev/null; then
                    echo -e "${GREEN}${ICON_SUCCESS} 已清理旧版配置${NC}"
                fi
            fi
            echo -e "${GREEN}${ICON_SUCCESS} Touch ID 已启用${NC}"
            return 0
        fi

        # Not configured in sudo_local yet.
        # Check if configured in sudo (Legacy)
        local is_legacy_configured=false
        if mole_pam_enables_touchid "$PAM_SUDO_FILE"; then
            is_legacy_configured=true
        fi

        # Refuse a directory target before staging, installing, or migrating legacy rules.
        if [[ -d "$PAM_SUDO_LOCAL_FILE" ]]; then
            log_error "拒绝写入目录: $PAM_SUDO_LOCAL_FILE"
            return 1
        fi

        # Stage sudo_local into a temp file and install it via secure_install_pam
        local write_success=false
        local staged=false
        if [[ ! -f "$PAM_SUDO_LOCAL_FILE" ]]; then
            # Create the file
            if temp_file=$(create_temp_file) &&
                printf '%s\n%s\n' "# sudo_local: local customizations for sudo" "$PAM_TID_LINE" >| "$temp_file"; then
                staged=true
            fi
        elif ! mole_pam_enables_touchid "$PAM_SUDO_LOCAL_FILE"; then
            # Append if not present, guaranteeing a trailing newline after existing content
            if temp_file=$(create_temp_file) && {
                LC_ALL=C awk '1' < "$PAM_SUDO_LOCAL_FILE" &&
                    printf '%s\n' "$PAM_TID_LINE"
            } >| "$temp_file"; then
                staged=true
            fi
        else
            write_success=true # Already there (should be caught by first check, but safe fallback)
        fi

        if [[ -n "$temp_file" ]]; then
            if $staged && secure_install_pam "$temp_file" "$PAM_SUDO_LOCAL_FILE"; then
                write_success=true
            else
                rm -f "$temp_file" # SAFE: mktemp staging file created above
            fi
        fi

        if $write_success; then
            # If we migrated from legacy, clean it up now
            if $is_legacy_configured; then
                temp_file=$(create_temp_file)
                _strip_pam_tid_to_file "$PAM_SUDO_FILE" "$temp_file" || return 1
                secure_install_pam "$temp_file" "$PAM_SUDO_FILE"
                log_success "Touch ID 已迁移到 sudo_local"
            else
                log_success "已通过 sudo_local 启用 Touch ID，可尝试: sudo ls"
            fi
            log_operation "touchid" "REBUILT" "$PAM_SUDO_LOCAL_FILE" "touchid enabled"
            return 0
        else
            log_error "无法写入 sudo_local"
            return 1
        fi
    fi

    # Legacy method: Modify sudo file directly

    # Check if already configured (Legacy)
    if is_touchid_configured; then
        echo -e "${GREEN}${ICON_SUCCESS} Touch ID 已启用${NC}"
        return 0
    fi

    # Create backup only if it doesn't exist to preserve original state
    if [[ ! -f "${PAM_SUDO_FILE}.mole-backup" ]]; then
        if ! sudo cp "$PAM_SUDO_FILE" "${PAM_SUDO_FILE}.mole-backup" 2> /dev/null; then
            log_error "无法创建备份"
            return 1
        fi
    fi

    # Create temp file
    temp_file=$(create_temp_file)

    # Insert pam_tid.so after the first comment block
    awk '
        BEGIN { inserted = 0 }
        /^#/ { print; next }
        !inserted && /^[^#]/ {
            print "'"$PAM_TID_LINE"'"
            inserted = 1
        }
        { print }
    ' "$PAM_SUDO_FILE" >| "$temp_file"

    # Verify content change
    if cmp -s "$PAM_SUDO_FILE" "$temp_file"; then
        log_error "无法修改配置"
        return 1
    fi

    # Apply the changes
    if secure_install_pam "$temp_file" "$PAM_SUDO_FILE" 2> /dev/null; then
        log_success "已启用 Touch ID，可尝试: sudo ls"
        log_operation "touchid" "REBUILT" "$PAM_SUDO_FILE" "touchid enabled"
        return 0
    else
        log_error "无法启用 Touch ID"
        return 1
    fi
}

# Disable Touch ID for sudo
disable_touchid() {
    # Cleanup trap handled by global EXIT trap
    local temp_file=""

    if touchid_dry_run_enabled; then
        if ! is_touchid_configured; then
            echo -e "${YELLOW}Touch ID 当前未启用${NC}"
        else
            echo -e "${GREEN}${ICON_SUCCESS} [预览] 将为 sudo 关闭 Touch ID${NC}"
            echo -e "${GRAY}${ICON_REVIEW} 目标文件: ${PAM_SUDO_FILE} 和/或 ${PAM_SUDO_LOCAL_FILE}${NC}"
        fi
        return 0
    fi

    if ! is_touchid_configured; then
        echo -e "${YELLOW}Touch ID 当前未启用${NC}"
        return 0
    fi

    # Check sudo_local first
    if [[ -f "$PAM_SUDO_LOCAL_FILE" ]] && mole_pam_enables_touchid "$PAM_SUDO_LOCAL_FILE"; then
        # Remove from sudo_local and legacy sudo rewrites via _strip_pam_tid_to_file
        # so an empty result (grep -v exits 1) or inherited noclobber succeeds,
        # while a failed temp-file open returns an error cleanly.
        temp_file=$(create_temp_file)
        _strip_pam_tid_to_file "$PAM_SUDO_LOCAL_FILE" "$temp_file" || return 1

        if secure_install_pam "$temp_file" "$PAM_SUDO_LOCAL_FILE" 2> /dev/null; then
            # Since we modified sudo_local, we should also check if it's in sudo file (legacy cleanup)
            if mole_pam_enables_touchid "$PAM_SUDO_FILE"; then
                temp_file=$(create_temp_file)
                _strip_pam_tid_to_file "$PAM_SUDO_FILE" "$temp_file" || return 1
                secure_install_pam "$temp_file" "$PAM_SUDO_FILE"
            fi
            echo -e "${GREEN}${ICON_SUCCESS} 已关闭 Touch ID，并从 sudo_local 移除${NC}"
            echo ""
            log_operation "touchid" "REBUILT" "$PAM_SUDO_LOCAL_FILE" "touchid disabled"
            return 0
        else
            log_error "无法从 sudo_local 关闭 Touch ID"
            return 1
        fi
    fi

    # Fallback to sudo file (legacy)
    if mole_pam_enables_touchid "$PAM_SUDO_FILE"; then
        # Create backup only if it doesn't exist
        if [[ ! -f "${PAM_SUDO_FILE}.mole-backup" ]]; then
            if ! sudo cp "$PAM_SUDO_FILE" "${PAM_SUDO_FILE}.mole-backup" 2> /dev/null; then
                log_error "无法创建备份"
                return 1
            fi
        fi

        # Remove pam_tid.so line
        temp_file=$(create_temp_file)
        _strip_pam_tid_to_file "$PAM_SUDO_FILE" "$temp_file" || return 1

        if secure_install_pam "$temp_file" "$PAM_SUDO_FILE" 2> /dev/null; then
            echo -e "${GREEN}${ICON_SUCCESS} 已关闭 Touch ID${NC}"
            echo ""
            log_operation "touchid" "REBUILT" "$PAM_SUDO_FILE" "touchid disabled"
            return 0
        else
            log_error "无法关闭 Touch ID"
            return 1
        fi
    fi

    # Should not reach here if is_touchid_configured was true
    log_error "找不到可关闭的 Touch ID 配置"
    return 1
}

# Interactive menu
show_menu() {
    echo ""
    show_status
    if is_touchid_configured; then
        echo -ne "${PURPLE}${ICON_CONFIRM}${NC} 按 ${GREEN}Enter${NC} 关闭，按 ${GRAY}Q${NC} 退出: "
        if ! IFS= read -r -s -n1 key; then
            printf '\n'
            return 1
        fi
        drain_pending_input # Clean up any escape sequence remnants
        echo ""

        case "$key" in
            $'\e' | q | Q) # ESC or Q
                return 0
                ;;
            "" | $'\n' | $'\r')   # Enter
                printf "\r\033[K" # Clear the prompt line
                disable_touchid
                ;;
            *)
                echo ""
                log_error "无效按键"
                ;;
        esac
    else
        echo -ne "${PURPLE}${ICON_CONFIRM}${NC} 按 ${GREEN}Enter${NC} 启用，按 ${GRAY}Q${NC} 退出: "
        if ! IFS= read -r -s -n1 key; then
            printf '\n'
            return 1
        fi
        drain_pending_input # Clean up any escape sequence remnants

        case "$key" in
            $'\e' | q | Q) # ESC or Q
                return 0
                ;;
            "" | $'\n' | $'\r')   # Enter
                printf "\r\033[K" # Clear the prompt line
                enable_touchid
                ;;
            *)
                echo ""
                log_error "无效按键"
                ;;
        esac
    fi
}

# Main
main() {
    local command=""
    local arg

    for arg in "$@"; do
        case "$arg" in
            "--dry-run" | "-n")
                export MOLE_DRY_RUN=1
                ;;
            "--help" | "-h")
                show_touchid_help
                return 0
                ;;
            enable | disable | status)
                if [[ -z "$command" ]]; then
                    command="$arg"
                else
                    log_error "每次运行只支持一个 touchid 命令"
                    return 1
                fi
                ;;
            *)
                log_error "未知命令: $arg"
                return 1
                ;;
        esac
    done

    if touchid_dry_run_enabled; then
        echo -e "${YELLOW}${ICON_DRY_RUN} 预览模式${NC}，不会修改 sudo 认证文件"
        echo ""
    fi

    case "$command" in
        enable)
            enable_touchid
            ;;
        disable)
            disable_touchid
            ;;
        status)
            show_status
            ;;
        "")
            show_menu
            ;;
        *)
            log_error "未知命令: $command"
            exit 1
            ;;
    esac
}

main "$@"
