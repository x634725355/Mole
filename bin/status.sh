#!/bin/bash
# Mole - Status command.
# Runs the Go system status panel.
# Shows live system metrics.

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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GO_BIN="$SCRIPT_DIR/status-go"
if [[ -x "$GO_BIN" ]]; then
    exec "$GO_BIN" "$@"
fi

echo "未找到内置状态程序。请重新安装 Mole，或运行 mo update 恢复。" >&2
exit 1
