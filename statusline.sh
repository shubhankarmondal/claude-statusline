#!/bin/sh
# statusline.sh - POSIX launcher for claude-statusline.
#
# Usage (settings.json, written by install.sh):
#   "statusLine": {"type": "command", "command": "sh /path/to/claude-statusline/statusline.sh"}
# Manual check:
#   printf '{}' | sh statusline.sh
#
# Claude Code pipes a JSON payload on stdin. This script execs statusline.py
# (found next to this file) with python3, or with $CLAUDE_STATUSLINE_PYTHON
# when that is set; stdin and arguments pass straight through. Without a
# usable Python it prints a one-line ASCII notice instead and exits 0.

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P) || here=

if [ -n "${CLAUDE_STATUSLINE_PYTHON:-}" ]; then
    py=$CLAUDE_STATUSLINE_PYTHON
else
    py=python3
fi
case $py in
    */*)
        if [ ! -f "$py" ] || [ ! -x "$py" ]; then
            py=
        fi
        ;;
    *)
        py=$(command -v "$py" 2>/dev/null) || py=
        case $py in
            /*) ;;
            *) py= ;;
        esac
        ;;
esac

# On macOS /usr/bin/python3 is a stub until the Xcode Command Line Tools are
# installed; running it would open an install dialog on every refresh.
if [ "$py" = /usr/bin/python3 ] && [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    xcode-select -p >/dev/null 2>&1 || py=
fi

if [ -n "$py" ] && [ -n "$here" ] && [ -f "$here/statusline.py" ]; then
    exec "$py" "$here/statusline.py" "$@"
fi

# Fallback: consume the payload, then show the folder name and the reason.
[ -t 0 ] || cat >/dev/null 2>&1

dir=${PWD:-}
[ -n "$dir" ] || dir=$(pwd 2>/dev/null)
dir=${dir%/}
dir=${dir##*/}
[ -n "$dir" ] || dir=/

if [ -n "$py" ]; then
    why='statusline.py not found'
else
    why='python3 not found'
fi
printf '%s  (claude-statusline: %s)\n' "$dir" "$why" | LC_ALL=C tr -c '\040-\176\n' '[?*]'
exit 0
