#!/bin/bash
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/core/common.sh"
source "$ROOT_DIR/lib/core/commands.sh"

command_names=()
for entry in "${MOLE_COMMANDS[@]}"; do
    command_names+=("${entry%%:*}")
done
command_words="${command_names[*]}"
clean_option_words="--dry-run -n --external --whitelist --debug --help -h"
analyze_option_words="--json --help -h"
history_option_words="--json --limit --help -h"
purge_option_words="--paths --dry-run -n --yes --include-empty --debug --help -h"

emit_zsh_subcommands() {
    for entry in "${MOLE_COMMANDS[@]}"; do
        printf "        '%s:%s'\n" "${entry%%:*}" "${entry#*:}"
    done
}

emit_fish_completions() {
    local cmd="$1"
    for entry in "${MOLE_COMMANDS[@]}"; do
        local name="${entry%%:*}"
        local desc="${entry#*:}"
        printf 'complete -f -c %s -n "__fish_mole_no_subcommand" -a %s -d "%s"\n' "$cmd" "$name" "$desc"
    done

    printf '\n'
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l dry-run -s n -d "预览清理，不实际更改"\n' "$cmd"
    printf 'complete -c %s -n "__fish_seen_subcommand_from clean" -l external -r -a "(__fish_complete_directories)" -d "清理外接卷上的系统元数据"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l whitelist -d "管理受保护路径"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l debug -d "显示详细日志"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from clean" -l help -s h -d "显示帮助"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from analyze analyse" -l json -d "以 JSON 输出分析结果"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from analyze analyse" -l help -s h -d "显示帮助"\n' "$cmd"
    printf 'complete -c %s -n "__fish_seen_subcommand_from analyze analyse; and not __fish_seen_argument -l json -l help -s h" -a "(__fish_complete_directories)" -d "要分析的路径"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from history" -l json -d "以 JSON 输出历史"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from history" -l limit -r -d "限制最近记录条数"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from history" -l help -s h -d "显示帮助"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l paths -d "编辑自定义扫描目录"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l dry-run -s n -d "预览清理，不实际更改"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l include-empty -d "显示大小为零的项目产物目录"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l yes -d "确认无人值守清理符合条件的产物"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l debug -d "显示详细日志"\n' "$cmd"
    printf 'complete -f -c %s -n "__fish_seen_subcommand_from purge" -l help -s h -d "显示帮助"\n' "$cmd"
    printf '\n'
    local shell_name
    for shell_name in bash zsh fish; do
        printf 'complete -f -c %s -n "__fish_seen_subcommand_from completion; and not __fish_seen_subcommand_from bash zsh fish" -a %s -d "生成 %s 补全"\n' \
            "$cmd" "$shell_name" "$shell_name"
    done
}

# A dotfile chain is followed to its final file; a broken link or a cycle
# leaves the config untouched and says what to fix.
_completion_rc_target() {
    mole_resolve_link_chain "$1" && return 0
    log_error "无法跟随 shell 配置链接 ${1}，因此未做更改。请修复或删除该链接，然后重新运行 mo completion"
    return 1
}

# Rewrite the resolved config $1 without Mole's completion lines. grep exits 1
# when no line is left, which is still a complete copy; any higher status means
# the copy is short (a full disk, for one), so the config is left as it was.
_completion_strip_mole_lines() {
    local target="$1" original_mode="" temp_file="" grep_rc=0
    original_mode="$("$STAT_BSD" -f '%Mp%Lp' "$target" 2> /dev/null || true)"
    # Beside the target, so the final mv is a rename within one file system.
    temp_file="$(mktemp "${target%/*}/.mole-completion.XXXXXX")" || {
        log_error "无法创建临时文件，因此 $target 未做更改"
        return 1
    }
    # >| because mktemp already created the file and noclobber may be set.
    grep -Ev "$MOLE_COMPLETION_LINE_PATTERN" "$target" >| "$temp_file" || grep_rc=$?
    # A redirect that cannot open the file also returns 1, like a grep that
    # kept no line, so 1 only counts when the target has nothing else to keep.
    if [[ $grep_rc -eq 1 ]] && grep -Eqv "$MOLE_COMPLETION_LINE_PATTERN" "$target"; then
        grep_rc=2
    fi
    if [[ $grep_rc -gt 1 ]]; then
        rm -f "$temp_file" || true # SAFE: exact mktemp-created scratch file
        log_error "无法重写 ${target}，因此未做更改"
        return 1
    fi
    if ! mv "$temp_file" "$target"; then
        rm -f "$temp_file" || true # SAFE: exact mktemp-created scratch file
        log_error "无法替换 ${target}，因此未做更改"
        return 1
    fi
    if [[ -n "$original_mode" ]]; then
        chmod "$original_mode" "$target" 2> /dev/null || true
    fi
}

remove_stale_completion_entries() {
    local config_file="$1"
    local success_message="$2"

    if [[ ! -f "$config_file" ]] || ! grep -Eq "$MOLE_COMPLETION_LINE_PATTERN" "$config_file" 2> /dev/null; then
        return 1
    fi

    local target
    target="$(_completion_rc_target "$config_file")" || return 1
    _completion_strip_mole_lines "$target" || return 1
    [[ -n "$success_message" ]] && echo -e "${GREEN}${ICON_SUCCESS}${NC} $success_message"
    return 0
}

if [[ $# -gt 0 ]]; then
    normalized_args=()
    while [[ $# -gt 0 ]]; do
        arg="$1"
        shift
        case "$arg" in
            --)
                case "${#normalized_args[@]}:$#:${1:-}" in
                    0:1:bash | 0:1:zsh | 0:1:fish) normalized_args+=("$1") ;;
                    1:0:) ;;
                    *)
                        printf '%s\n' '用法: mo completion [--dry-run] [bash|zsh|fish]' >&2
                        exit 1
                        ;;
                esac
                break
                ;;
            "--dry-run" | "-n")
                export MOLE_DRY_RUN=1
                ;;
            *)
                normalized_args+=("$arg")
                ;;
        esac
    done
    if [[ ${#normalized_args[@]} -gt 0 ]]; then
        set -- "${normalized_args[@]}"
    else
        set --
    fi
fi

# Auto-install mode when run without arguments
if [[ $# -eq 0 ]]; then
    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        echo -e "${YELLOW}${ICON_DRY_RUN} 预览模式${NC}，不会修改 shell 配置文件"
        echo ""
    fi

    # Detect current shell
    current_shell="${SHELL##*/}"
    if [[ -z "$current_shell" ]]; then
        current_shell="$(ps -p "$PPID" -o comm= 2> /dev/null | awk '{print $1}')"
    fi

    completion_name=""
    if command -v mole > /dev/null 2>&1; then
        completion_name="mole"
    elif command -v mo > /dev/null 2>&1; then
        completion_name="mo"
    fi

    # Fish uses a separate install path: write to ~/.config/fish/completions/ so
    # both `mole` and `mo` load completions independently on terminal startup.
    if [[ "$current_shell" == "fish" ]]; then
        fish_dir="${HOME}/.config/fish/completions"
        mole_file="${fish_dir}/mole.fish"
        mo_file="${fish_dir}/mo.fish"
        config_fish="${HOME}/.config/fish/config.fish"

        if [[ -z "$completion_name" ]]; then
            # Clean up any stale config.fish entries even when mole is not in PATH
            if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
                remove_stale_completion_entries "$config_fish" "已从 config.fish 移除过期补全条目" || true
            fi
            log_error "PATH 中未找到 mole，请先安装 Mole 再启用补全"
            exit 1
        fi

        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            echo -e "${GRAY}${ICON_REVIEW} [预览] 将写入 Fish 补全到:${NC}"
            echo "  $mole_file"
            echo "  $mo_file"
            echo ""
            echo -e "${GREEN}${ICON_SUCCESS}${NC} 预览完成，未做任何更改"
            exit 0
        fi

        # Remove stale config.fish source-based entries (previous install method)
        if remove_stale_completion_entries "$config_fish" "已从 config.fish 移除过期的 source 条目"; then
            echo ""
        fi

        # Prompt only on first install; silently update if files exist
        if [[ ! -f "$mole_file" ]]; then
            echo ""
            echo -e "${GRAY}将写入 Fish 补全到:${NC}"
            echo "  $mole_file"
            echo "  $mo_file"
            echo ""
            echo -ne "${PURPLE}${ICON_ARROW}${NC} 为 ${GREEN}fish${NC} 启用补全? ${GRAY}Enter 确认 / Q 取消${NC}: "
            if ! IFS= read -r -s -n1 key; then
                echo ""
                echo -e "${YELLOW}已取消${NC}"
                exit 1
            fi
            drain_pending_input
            echo ""

            case "$key" in
                $'\e' | [Qq] | [Nn])
                    echo -e "${YELLOW}已取消${NC}"
                    exit 0
                    ;;
                "" | $'\n' | $'\r' | [Yy]) ;;
                *)
                    log_error "无效按键"
                    exit 1
                    ;;
            esac
        fi

        mkdir -p "$fish_dir"
        "$completion_name" completion fish >| "$mole_file"
        # mo.fish sources mole.fish so Fish loads mo completions on `mo<Tab>`
        printf '# Mole completions for mo (alias) -- auto-generated, do not edit\n' >| "$mo_file"
        printf 'source %s\n' "$mole_file" >> "$mo_file"

        if [[ -f "$mole_file" ]]; then
            echo -e "${GREEN}${ICON_SUCCESS}${NC} 已将 Fish 补全写入 $fish_dir"
        fi
        echo ""
        exit 0
    fi

    case "$current_shell" in
        bash)
            config_file="${HOME}/.bashrc"
            [[ -f "${HOME}/.bash_profile" ]] && config_file="${HOME}/.bash_profile"
            # shellcheck disable=SC2016
            completion_line='if output="$('"$completion_name"' completion bash 2>/dev/null)"; then eval "$output"; fi'
            ;;
        zsh)
            config_file="${HOME}/.zshrc"
            # shellcheck disable=SC2016
            completion_line='if output="$('"$completion_name"' completion zsh 2>/dev/null)"; then eval "$output"; fi'
            ;;
        *)
            log_error "不支持的 shell: $current_shell"
            echo "  mole completion <bash|zsh|fish>"
            exit 1
            ;;
    esac

    if [[ -z "$completion_name" ]]; then
        if [[ -f "$config_file" ]] && grep -Eq "$MOLE_COMPLETION_LINE_PATTERN" "$config_file" 2> /dev/null; then
            if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
                echo -e "${GRAY}${ICON_REVIEW} [预览] 将从 $config_file 移除过期补全条目${NC}"
                echo ""
            else
                target="$(_completion_rc_target "$config_file")" || exit 1
                _completion_strip_mole_lines "$target" || exit 1
                echo -e "${GREEN}${ICON_SUCCESS}${NC} 已从 $config_file 移除过期补全条目"
                echo ""
            fi
        fi
        log_error "PATH 中未找到 mole，请先安装 Mole 再启用补全"
        exit 1
    fi

    # Check if already installed and normalize to latest line
    if [[ -f "$config_file" ]] && grep -Eq "$MOLE_COMPLETION_LINE_PATTERN" "$config_file" 2> /dev/null; then
        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            echo -e "${GRAY}${ICON_REVIEW} [预览] 将规范 $config_file 中的补全条目${NC}"
            echo ""
            exit 0
        fi

        target="$(_completion_rc_target "$config_file")" || exit 1
        _completion_strip_mole_lines "$target" || exit 1
        {
            echo ""
            echo "# Mole shell completion"
            echo "$completion_line"
        } >> "$config_file"
        echo ""
        echo -e "${GREEN}${ICON_SUCCESS}${NC} 已更新 $config_file 中的 shell 补全"
        echo ""
        exit 0
    fi

    # Prompt user for installation
    echo ""
    echo -e "${GRAY}将添加到 ${config_file}:${NC}"
    echo "  $completion_line"
    echo ""
    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        echo -e "${GREEN}${ICON_SUCCESS}${NC} 预览完成，未做任何更改"
        exit 0
    fi

    echo -ne "${PURPLE}${ICON_ARROW}${NC} 为 ${GREEN}${current_shell}${NC} 启用补全? ${GRAY}Enter 确认 / Q 取消${NC}: "
    if ! IFS= read -r -s -n1 key; then
        echo ""
        echo -e "${YELLOW}已取消${NC}"
        exit 1
    fi
    drain_pending_input
    echo ""

    case "$key" in
        $'\e' | [Qq] | [Nn])
            echo -e "${YELLOW}已取消${NC}"
            exit 0
            ;;
        "" | $'\n' | $'\r' | [Yy]) ;;
        *)
            log_error "无效按键"
            exit 1
            ;;
    esac

    # Create config file if it doesn't exist
    if [[ ! -f "$config_file" ]]; then
        mkdir -p "$(dirname "$config_file")"
        touch "$config_file"
    fi

    # Remove previous Mole completion lines to avoid duplicates
    if [[ -f "$config_file" ]]; then
        target="$(_completion_rc_target "$config_file")" || exit 1
        _completion_strip_mole_lines "$target" || exit 1
    fi

    # Add completion line
    {
        echo ""
        echo "# Mole shell completion"
        echo "$completion_line"
    } >> "$config_file"

    echo -e "${GREEN}${ICON_SUCCESS}${NC} 已将补全添加到 $config_file"
    echo ""
    echo ""
    echo -e "${GRAY}立即生效:${NC}"
    echo -e "  ${GREEN}source $config_file${NC}"
    exit 0
fi

case "$1" in
    bash)
        cat << EOF
_mole_completions()
{
    local cur_word prev_word subcommand i path
    cur_word="\${COMP_WORDS[\$COMP_CWORD]}"
    prev_word="\${COMP_WORDS[\$COMP_CWORD-1]}"
    subcommand="\${COMP_WORDS[1]}"

    if [ "\$COMP_CWORD" -eq 1 ]; then
        COMPREPLY=( \$(compgen -W "$command_words" -- "\$cur_word") )
    else
        for ((i = 2; i < \$COMP_CWORD; i++)); do
            [[ "\${COMP_WORDS[i]}" == -- ]] || continue
            COMPREPLY=()
            case "\$subcommand" in
                analyze|analyse)
                    while IFS= read -r path; do
                        printf -v path '%q' "\$path"
                        COMPREPLY+=("\$path")
                    done < <(compgen -f -- "\$cur_word")
                    ;;
                completion)
                    if (( i == 2 && \$COMP_CWORD == 3 )); then
                        COMPREPLY=( \$(compgen -W "bash zsh fish" -- "\$cur_word") )
                    fi
                    ;;
            esac
            return 0
        done
        case "\$subcommand" in
            clean)
                case "\$prev_word" in
                    --external)
                        COMPREPLY=( \$(compgen -d -- "\$cur_word") )
                        ;;
                    *)
                        COMPREPLY=( \$(compgen -W "$clean_option_words" -- "\$cur_word") )
                        ;;
                esac
                ;;
            analyze|analyse)
                if [[ "\$cur_word" == -* ]]; then
                    COMPREPLY=( \$(compgen -W "$analyze_option_words" -- "\$cur_word") )
                else
                    COMPREPLY=( \$(compgen -f -- "\$cur_word") )
                fi
                ;;
            history)
                COMPREPLY=( \$(compgen -W "$history_option_words" -- "\$cur_word") )
                ;;
            purge)
                COMPREPLY=( \$(compgen -W "$purge_option_words" -- "\$cur_word") )
                ;;
            completion)
                COMPREPLY=( \$(compgen -W "bash zsh fish" -- "\$cur_word") )
                ;;
            *)
                COMPREPLY=()
                ;;
        esac
    fi
}

complete -F _mole_completions mole mo
EOF
        ;;
    zsh)
        printf '#compdef mole mo\n\n'
        printf '_mole() {\n'
        printf '    local -a subcommands\n'
        printf '    subcommands=(\n'
        emit_zsh_subcommands
        printf '    )\n'
        printf '    if (( CURRENT == 2 )); then\n'
        printf "        _describe 'subcommand' subcommands\n"
        printf '        return\n'
        printf '    fi\n'
        printf "    case \"\$words[2]\" in\n"
        printf '        clean)\n'
        printf '            _arguments -S \\\n'
        printf "                '--dry-run[预览清理，不实际更改]' \\\\\n"
        printf "                '-n[预览清理，不实际更改]' \\\\\n"
        printf "                '--external[清理外接卷上的系统元数据]:path:_files -/' \\\\\n"
        printf "                '--whitelist[管理受保护路径]' \\\\\n"
        printf "                '--debug[显示详细日志]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[显示帮助]'\n"
        printf '            ;;\n'
        printf '        analyze|analyse)\n'
        printf '            _arguments -S \\\n'
        printf "                '--json[以 JSON 输出分析结果]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[显示帮助]' \\\\\n"
        printf "                '*:path:_files'\n"
        printf '            ;;\n'
        printf '        history)\n'
        printf '            _arguments -S \\\n'
        printf "                '--json[以 JSON 输出历史]' \\\\\n"
        printf "                '--limit[限制最近记录条数]:limit:' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[显示帮助]'\n"
        printf '            ;;\n'
        printf '        purge)\n'
        printf '            _arguments -S \\\n'
        printf "                '--paths[编辑自定义扫描目录]' \\\\\n"
        printf "                '--dry-run[预览清理，不实际更改]' \\\\\n"
        printf "                '-n[预览清理，不实际更改]' \\\\\n"
        printf "                '--include-empty[显示大小为零的项目产物目录]' \\\\\n"
        printf "                '--yes[确认无人值守清理符合条件的产物]' \\\\\n"
        printf "                '--debug[显示详细日志]' \\\\\n"
        printf "                '(-h --help)'{-h,--help}'[显示帮助]'\n"
        printf '            ;;\n'
        printf '        completion)\n'
        printf "            _arguments -S '1:shell:(bash zsh fish)'\n"
        printf '            ;;\n'
        printf '        *)\n'
        printf "            _describe 'subcommand' subcommands\n"
        printf '            ;;\n'
        printf '    esac\n'
        printf '}\n\n'
        printf 'compdef _mole mole mo\n'
        ;;
    fish)
        printf '# Completions for mole\n'
        emit_fish_completions mole
        printf '\n# Completions for mo (alias)\n'
        emit_fish_completions mo
        printf '\nfunction __fish_mole_no_subcommand\n'
        printf '    for i in (commandline -opc)\n'
        # shellcheck disable=SC2016
        printf '        if contains -- $i %s\n' "$command_words"
        printf '            return 1\n'
        printf '        end\n'
        printf '    end\n'
        printf '    return 0\n'
        printf 'end\n'
        ;;
    *)
        cat << 'EOF'
用法: mole completion [bash|zsh|fish]

为 mole 和 mo 命令配置 shell Tab 补全。

自动安装:
  mole completion              # 自动检测 shell 并安装
  mole completion --dry-run    # 预览配置更改，不写入文件

手动安装:
  mole completion bash         # 生成 bash 补全脚本
  mole completion zsh          # 生成 zsh 补全脚本
  mole completion fish         # 生成 fish 补全脚本

示例:
  # 自动安装（推荐）
  mole completion

  # 手动安装 - Bash
  eval "$(mole completion bash)"

  # 手动安装 - Zsh
  eval "$(mole completion zsh)"

  # 手动安装 - Fish
  mole completion fish | source
EOF
        [[ "$1" == "--help" || "$1" == "-h" ]] && exit 0
        exit 1
        ;;
esac
