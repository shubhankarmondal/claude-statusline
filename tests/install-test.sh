#!/bin/sh
# shellcheck disable=SC2012,SC2317,SC2329
# SC2012: `ls -l` is the portable way to read file modes (stat flags differ
# between GNU and BSD). SC2317/SC2329: the check helpers are called
# indirectly through chk.
#
# Installer test for claude-statusline.
#
# Exercises install.sh (install, reinstall, --uninstall, --dry-run,
# --config-dir, error paths) against throwaway config dirs. HOME, TMPDIR and
# CLAUDE_CONFIG_DIR all point into a temporary directory, so your real
# ~/.claude/settings.json is never read or written.
#
# Usage: sh tests/install-test.sh      (from any directory; POSIX sh, dash OK)
# Output is TAP-like; the exit status is 1 if any check fails.

set -u

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd -P) || exit 1
FIX="$TEST_DIR/fixtures"
INSTALL="$ROOT/install.sh"

for f in install.sh statusline.py statusline.sh; do
    if [ ! -f "$ROOT/$f" ]; then
        printf 'Bail out! %s not found in %s\n' "$f" "$ROOT"
        exit 1
    fi
done
if ! command -v python3 >/dev/null 2>&1; then
    printf 'Bail out! python3 not found on PATH\n'
    exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/claude-statusline-install.XXXXXX") || {
    printf 'Bail out! mktemp failed\n'
    exit 1
}
WORK=$(CDPATH='' cd -- "$WORK" && pwd -P) || exit 1
cleanup() {
    if [ -n "${WORK:-}" ] && [ -d "$WORK" ]; then
        chmod -R u+rwx "$WORK" 2>/dev/null
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# ---------------------------------------------------------------- isolation
umask 022
HOME="$WORK/home"
TMPDIR="$WORK/tmp"
mkdir -p "$HOME" "$TMPDIR" "$WORK/elsewhere" "$WORK/myproj"
export HOME TMPDIR
unset CLAUDE_CODE_CONFIG_DIR \
    CLAUDE_STATUSLINE_ASCII CLAUDE_STATUSLINE_NO_COLOR \
    CLAUDE_STATUSLINE_CACHE_TTL CLAUDE_STATUSLINE_MODEL_LIMITS \
    CLAUDE_STATUSLINE_PROFILE CLAUDE_STATUSLINE_GIT CLAUDE_STATUSLINE_PYTHON \
    CLAUDE_STATUSLINE_DEBUG CLAUDE_STATUSLINE_NOW COLUMNS
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
GIT_CEILING_DIRECTORIES=$WORK
GIT_CONFIG_NOSYSTEM=1
export GIT_CEILING_DIRECTORIES GIT_CONFIG_NOSYSTEM
# A decoy config dir: every test passes --config-dir, which must win over it.
DECOY="$WORK/env-config-dir"
CLAUDE_CONFIG_DIR=$DECOY
export CLAUDE_CONFIG_DIR
NO_COLOR=1
CLAUDE_STATUSLINE_NOW=1750000000
export NO_COLOR CLAUDE_STATUSLINE_NOW
cd "$WORK/elsewhere" || exit 1

UIDN=$(id -u)
CACHE_D="$TMPDIR/claude-statusline-$UIDN"
BAK_GLOB='settings.json.bak-claude-statusline-'

sed "s|__CWD__|$WORK/myproj|g" "$FIX/full.json" > "$WORK/payload.json"

# JSON checks, done in Python so key order and unicode are compared exactly.
CHK="$WORK/check.py"
cat > "$CHK" <<'PYEOF'
import json
import shlex
import sys
import time


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def show(obj):
    return json.dumps(obj, ensure_ascii=False, sort_keys=False)


def fail(msg):
    print(msg)
    sys.exit(1)


cmd, args = sys.argv[1], sys.argv[2:]

if cmd == "quote":
    # quote PATH -> the statusLine command the installer must write
    print("sh " + shlex.quote(args[0]))

elif cmd == "fresh-entry":
    # fresh-entry SETTINGS CMD: statusLine is exactly the documented entry
    got = load(args[0]).get("statusLine")
    want = {"type": "command", "command": args[1], "padding": 0}
    if got != want:
        fail("statusLine = %s\nexpected   = %s" % (show(got), show(want)))

elif cmd == "ours":
    # ours SETTINGS CMD: type/command are ours (other statusLine keys free)
    got = load(args[0]).get("statusLine")
    if not isinstance(got, dict) or got.get("type") != "command" or got.get("command") != args[1]:
        fail("statusLine = %s\nexpected type=command, command=%s" % (show(got), args[1]))

elif cmd == "key-equals":
    # key-equals SETTINGS KEY JSON: settings[KEY] == JSON
    d = load(args[0])
    want = json.loads(args[2])
    if d.get(args[1], "<absent>") != want:
        fail("%s = %s\nexpected = %s" % (args[1], show(d.get(args[1], "<absent>")), show(want)))

elif cmd == "statusline-equals-file":
    # statusline-equals-file SETTINGS FILE: settings.statusLine == json(FILE)
    got = load(args[0]).get("statusLine", "<absent>")
    want = load(args[1])
    if got != want:
        fail("statusLine = %s\nexpected   = %s" % (show(got), show(want)))

elif cmd == "statusline-of":
    # statusline-of SETTINGS OUT: write settings.statusLine to OUT as JSON
    with open(args[1], "w", encoding="utf-8") as f:
        json.dump(load(args[0])["statusLine"], f, ensure_ascii=False)

elif cmd == "get-command":
    print(load(args[0])["statusLine"]["command"])

elif cmd == "no-key":
    d = load(args[0])
    if args[1] in d:
        fail("%s still present: %s" % (args[1], show(d[args[1]])))

elif cmd == "same-except-statusline":
    # same-except-statusline OLD NEW: every other key identical, same order
    old, new = load(args[0]), load(args[1])
    ko = [k for k in old if k != "statusLine"]
    kn = [k for k in new if k != "statusLine"]
    if ko != kn:
        fail("key order changed:\n old %s\n new %s" % (ko, kn))
    for k in ko:
        if old[k] != new[k]:
            fail("key %s changed:\n old %s\n new %s" % (k, show(old[k]), show(new[k])))
    if "statusLine" in old and "statusLine" in new:
        if list(old).index("statusLine") != list(new).index("statusLine"):
            fail("statusLine moved: %s -> %s" % (list(old), list(new)))

elif cmd == "equal":
    # equal OLD NEW: identical objects with identical top-level key order
    old, new = load(args[0]), load(args[1])
    if old != new or list(old) != list(new):
        fail("objects differ:\n old %s\n new %s" % (show(old), show(new)))

elif cmd == "format":
    # format SETTINGS: written with indent=2, ensure_ascii=False, newline
    with open(args[0], encoding="utf-8") as f:
        text = f.read()
    want = json.dumps(json.loads(text), indent=2, ensure_ascii=False) + "\n"
    if text != want:
        fail("not formatted as indent=2/ensure_ascii=False + newline:\n%s" % text)

elif cmd == "set-statusline":
    # set-statusline SETTINGS JSON: rewrite statusLine in place (indent=2)
    d = load(args[0])
    d["statusLine"] = json.loads(args[1])
    with open(args[0], "w", encoding="utf-8") as f:
        f.write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")

elif cmd == "update-statusline":
    # update-statusline SETTINGS JSON: merge keys into statusLine (indent=2)
    d = load(args[0])
    d["statusLine"].update(json.loads(args[1]))
    with open(args[0], "w", encoding="utf-8") as f:
        f.write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")

elif cmd == "stamps":
    # stamps FROM TO: backup timestamps for now+FROM .. now+TO seconds
    now = int(time.time())
    for i in range(int(args[0]), int(args[1]) + 1):
        print(time.strftime("%Y%m%d%H%M%S", time.localtime(now + i)))

else:
    fail("check.py: unknown command %s" % cmd)
PYEOF

# ---------------------------------------------------------------- helpers
T_NUM=0
T_FAIL=0
RC=0
OUT=''
: > "$WORK/out"

pass() {
    T_NUM=$((T_NUM + 1))
    printf 'ok %d - %s\n' "$T_NUM" "$1"
}

# fail DESC [DETAIL]: report a failure plus the last installer output.
fail() {
    T_NUM=$((T_NUM + 1))
    T_FAIL=$((T_FAIL + 1))
    printf 'not ok %d - %s\n' "$T_NUM" "$1"
    if [ $# -ge 2 ] && [ -n "$2" ]; then
        printf '%s\n' "$2" | LC_ALL=C sed 's/^/#   /'
    fi
    printf '#   last command exit status: %s\n' "$RC"
    printf '%s\n' "$OUT" | LC_ALL=C sed 's/^/#   output: /'
}

# inst [-C DIR] [-u NAME] [NAME=VALUE]... -- INSTALL-ARGS...
# Runs `sh install.sh ARGS` from $WORK/elsewhere (or DIR) with stdin closed.
# Sets RC and OUT (stdout and stderr combined).
# shellcheck disable=SC2163
inst() {
    (
        while [ $# -gt 0 ]; do
            case $1 in
                --) shift; break ;;
                -C) cd "$2" || exit 97; shift 2 ;;
                -u) unset "$2"; shift 2 ;;
                *=*) export "$1"; shift ;;
                *) printf 'inst: bad argument %s\n' "$1" >&2; exit 98 ;;
            esac
        done
        exec sh "$INSTALL" ${1+"$@"}
    ) > "$WORK/out" 2>&1 < /dev/null
    RC=$?
    OUT=$(cat "$WORK/out")
}

# chk DESC COMMAND...: pass if COMMAND succeeds; on failure show its output.
chk() {
    ck_desc=$1
    shift
    if ${1+"$@"} > "$WORK/chk.out" 2>&1; then
        pass "$ck_desc"
    else
        fail "$ck_desc" "$(cat "$WORK/chk.out")"
    fi
}

py() {
    python3 "$CHK" ${1+"$@"}
}

rc_is() {
    if [ "$RC" -eq "$2" ]; then
        pass "$1"
    else
        fail "$1" "expected exit status $2"
    fi
}

rc_nonzero() {
    if [ "$RC" -ne 0 ]; then
        pass "$1"
    else
        fail "$1" "expected a non-zero exit status"
    fi
}

has() {
    case $OUT in
        *"$2"*) pass "$1" ;;
        *) fail "$1" "expected output to contain: $2" ;;
    esac
}

nonempty_out() {
    if [ -n "$OUT" ]; then
        pass "$1"
    else
        fail "$1" "expected some output"
    fi
}

absent() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        printf 'exists: %s\n' "$1"
        ls -la "$1" 2>&1
        return 1
    fi
    return 0
}

present() {
    if [ -e "$1" ]; then
        return 0
    fi
    printf 'missing: %s\n' "$1"
    return 1
}

same_bytes() {
    if cmp -s "$1" "$2"; then
        return 0
    fi
    printf 'files differ: %s %s\n' "$1" "$2"
    printf -- '--- %s\n' "$1"
    cat "$1"
    printf -- '--- %s\n' "$2"
    cat "$2"
    return 1
}

# mode_is PATH PREFIX: `ls -ld PATH` starts with PREFIX (e.g. -rwxr-xr-x).
mode_is() {
    mi_ls=$(ls -ld "$1" 2>&1)
    case $mi_ls in
        "$2"*) return 0 ;;
    esac
    printf 'ls -ld: %s (expected %s)\n' "$mi_ls" "$2"
    return 1
}

# count_backups DIR: number of settings.json backups in DIR.
count_backups() {
    set -- "$1/$BAK_GLOB"*
    if [ -e "$1" ]; then
        printf '%s\n' "$#"
    else
        printf '0\n'
    fi
}

backups_are() {
    ba_n=$(count_backups "$1")
    if [ "$ba_n" = "$2" ]; then
        return 0
    fi
    printf 'expected %s backup(s) in %s, found %s:\n' "$2" "$1" "$ba_n"
    ls -A "$1" 2>&1
    return 1
}

# backup_matching DIR FILE: some backup in DIR is byte-identical to FILE.
backup_matching() {
    for bm_f in "$1/$BAK_GLOB"*; do
        if [ -f "$bm_f" ] && cmp -s "$bm_f" "$2"; then
            return 0
        fi
    done
    printf 'no backup in %s matches %s\n' "$1" "$2"
    ls -A "$1" 2>&1
    return 1
}

# backup_names_ok DIR: every backup is named ...-YYYYmmddHHMMSS[-N].
backup_names_ok() {
    bn_bad=0
    for bn_f in "$1/$BAK_GLOB"*; do
        [ -e "$bn_f" ] || continue
        bn_base=${bn_f##*/}
        bn_stamp=${bn_base#"$BAK_GLOB"}
        case $bn_stamp in
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9]*) ;;
            *) printf 'bad backup name: %s\n' "$bn_base"; bn_bad=1 ;;
        esac
    done
    return "$bn_bad"
}

# only_entries DIR NAME_PATTERN...: every entry of DIR matches a pattern.
only_entries() {
    oe_dir=$1
    shift
    oe_bad=0
    for oe_f in "$oe_dir"/* "$oe_dir"/.[!.]* "$oe_dir"/..?*; do
        [ -e "$oe_f" ] || [ -L "$oe_f" ] || continue
        oe_base=${oe_f##*/}
        oe_ok=0
        for oe_pat in ${1+"$@"}; do
            # shellcheck disable=SC2254
            case $oe_base in
                $oe_pat) oe_ok=1 ;;
            esac
        done
        if [ "$oe_ok" = 0 ]; then
            printf 'unexpected entry: %s\n' "$oe_f"
            oe_bad=1
        fi
    done
    return "$oe_bad"
}

installed_ok() {
    for io_f in statusline.py statusline.sh; do
        present "$1/claude-statusline/$io_f" || return 1
        [ -x "$1/claude-statusline/$io_f" ] || { printf 'not executable: %s\n' "$io_f"; return 1; }
        mode_is "$1/claude-statusline/$io_f" -rwxr-xr-x || return 1
        same_bytes "$ROOT/$io_f" "$1/claude-statusline/$io_f" || return 1
    done
}

# render SETTINGS: run the installed statusLine command like Claude Code does.
render() {
    rd_cmd=$(py get-command "$1") || return 1
    (
        cd "$WORK/myproj" || exit 97
        sh -c "$rd_cmd"
    ) < "$WORK/payload.json" > "$WORK/render.out" 2>&1
    rd_rc=$?
    rd_text=$(cat "$WORK/render.out")
    case $rd_text in
        *"5H: 23% ↻ 2h 5m"*) [ "$rd_rc" -eq 0 ] && return 0 ;;
    esac
    printf 'command: %s\nexit status: %s\noutput: %s\n' "$rd_cmd" "$rd_rc" "$rd_text"
    return 1
}

make_cache() {
    mkdir -p "$CACHE_D" && chmod 700 "$CACHE_D" &&
        printf '{"version": 1, "windows": {}}\n' > "$CACHE_D/limits-0123456789ab.json"
}

printf '# repo: %s\n' "$ROOT"

# ---------------------------------------------------------------- fresh install
printf '# --- fresh install\n'
C1="$WORK/c1/.claude"
EXP1=$(py quote "$C1/claude-statusline/statusline.sh")
inst -- --config-dir "$C1"
rc_is "fresh install: exit 0" 0
has "fresh install: messages use the claude-statusline: prefix" "claude-statusline: "
has "fresh install: tells the user to restart" "Restart Claude Code to load it."
chk "fresh install: settings.json created" present "$C1/settings.json"
chk "fresh install: statusLine is the documented entry" py fresh-entry "$C1/settings.json" "$EXP1"
chk "fresh install: JSON written with indent=2 and a trailing newline" py format "$C1/settings.json"
chk "fresh install: new settings.json is 0644" mode_is "$C1/settings.json" -rw-r--r--
chk "fresh install: both scripts copied, identical, mode 755" installed_ok "$C1"
chk "fresh install: no backup when there was no settings.json" backups_are "$C1" 0
chk "fresh install: no previous-statusline.json" absent "$C1/claude-statusline/previous-statusline.json"
chk "fresh install: no stray files in the config dir" only_entries "$C1" settings.json claude-statusline
chk "fresh install: installed command renders a payload" render "$C1/settings.json"
chk "fresh install: --config-dir wins over CLAUDE_CONFIG_DIR" absent "$DECOY"
chk "fresh install: \$HOME/.claude untouched" absent "$HOME/.claude"

# ---------------------------------------------------------------- foreign statusLine
printf '# --- existing settings with a foreign statusLine\n'
C2="$WORK/c2"
mkdir -p "$C2"
cat > "$C2/settings.json" <<'EOF'
{
    "$schema": "https://json.schemastore.org/claude-code-settings.json",
    "model": "opus",
    "env": {"GREETING": "grüß dich", "EMPTY": ""},
    "permissions": {
        "allow": ["Bash(git status:*)", "Read(~/notes/**)"],
        "deny": [],
        "defaultMode": "acceptEdits"
    },
    "statusLine": {"type": "command", "command": "bash ~/old-statusline.sh --flag 'x y'", "padding": 2},
    "hooks": {"PostToolUse": [{"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "echo done"}]}]},
    "unicode": "日本語 ✓ émoji 🎉",
    "numbers": [1, 2.5, -3, 1000, null, true, false],
    "nested": {"a": {"b": {"c": [{"d": "deep"}]}}}
}
EOF
chmod 600 "$C2/settings.json"
cp "$C2/settings.json" "$WORK/s2.orig"
py statusline-of "$WORK/s2.orig" "$WORK/s2.foreign.json"
EXP2=$(py quote "$C2/claude-statusline/statusline.sh")

inst -- --config-dir "$C2"
rc_is "foreign: install exit 0" 0
nonempty_out "foreign: installer prints a notice"
chk "foreign: statusLine replaced with ours" py fresh-entry "$C2/settings.json" "$EXP2"
chk "foreign: all other keys identical (nested, unicode) and in the same order" \
    py same-except-statusline "$WORK/s2.orig" "$C2/settings.json"
chk "foreign: unicode kept unescaped, indent=2" py format "$C2/settings.json"
chk "foreign: previous-statusline.json holds the exact old value" \
    py statusline-equals-file "$WORK/s2.orig" "$C2/claude-statusline/previous-statusline.json"
chk "foreign: exactly one backup" backups_are "$C2" 1
chk "foreign: backup is byte-identical to the original" backup_matching "$C2" "$WORK/s2.orig"
chk "foreign: backup named settings.json.bak-claude-statusline-YYYYmmddHHMMSS" backup_names_ok "$C2"
chk "foreign: original file mode (0600) kept" mode_is "$C2/settings.json" -rw-------
chk "foreign: installed command renders a payload" render "$C2/settings.json"
cp "$C2/settings.json" "$WORK/s2.after1"
cp "$C2/claude-statusline/previous-statusline.json" "$WORK/s2.prev1"

printf '# --- reinstall is idempotent\n'
inst -- --config-dir "$C2"
rc_is "reinstall: exit 0" 0
chk "reinstall: settings.json byte-identical to after the first install" same_bytes "$WORK/s2.after1" "$C2/settings.json"
chk "reinstall: previous-statusline.json unchanged" same_bytes "$WORK/s2.prev1" "$C2/claude-statusline/previous-statusline.json"
chk "reinstall: previous-statusline.json is still the foreign value" \
    py statusline-equals-file "$WORK/s2.orig" "$C2/claude-statusline/previous-statusline.json"
chk "reinstall: no new backup when nothing changes" backups_are "$C2" 1
chk "reinstall: scripts still identical, mode 755" installed_ok "$C2"
chk "reinstall: no stray files in the config dir" only_entries "$C2" settings.json claude-statusline "$BAK_GLOB*"

printf '# --- uninstall restores the previous statusLine\n'
make_cache
inst -- --uninstall --config-dir "$C2"
rc_is "uninstall: exit 0" 0
chk "uninstall: settings identical to the original (incl. key order)" py equal "$WORK/s2.orig" "$C2/settings.json"
chk "uninstall: foreign statusLine restored exactly" py statusline-equals-file "$C2/settings.json" "$WORK/s2.foreign.json"
chk "uninstall: install folder removed" absent "$C2/claude-statusline"
chk "uninstall: settings backed up first" backups_are "$C2" 2
chk "uninstall: backup holds the pre-uninstall settings" backup_matching "$C2" "$WORK/s2.after1"
chk "uninstall: file mode (0600) kept" mode_is "$C2/settings.json" -rw-------
chk "uninstall: this uid's cache dir removed" absent "$CACHE_D"
cp "$C2/settings.json" "$WORK/s2.after-uninstall"

inst -- --uninstall --config-dir "$C2"
rc_is "second uninstall: exit 0" 0
nonempty_out "second uninstall: prints a message"
chk "second uninstall: settings.json unchanged" same_bytes "$WORK/s2.after-uninstall" "$C2/settings.json"
chk "second uninstall: no new backup" backups_are "$C2" 2
chk "second uninstall: install folder still absent" absent "$C2/claude-statusline"

# ---------------------------------------------------------------- no prior statusLine
printf '# --- no prior statusLine\n'
C3="$WORK/c3"
mkdir -p "$C3"
printf '{"model":"sonnet","env":{"X":"1"},"theme":"dark"}' > "$C3/settings.json"
cp "$C3/settings.json" "$WORK/s3.orig"
EXP3=$(py quote "$C3/claude-statusline/statusline.sh")
inst -- --config-dir "$C3"
rc_is "no prior statusLine: install exit 0" 0
chk "no prior statusLine: ours added" py fresh-entry "$C3/settings.json" "$EXP3"
chk "no prior statusLine: other keys identical, same order" py same-except-statusline "$WORK/s3.orig" "$C3/settings.json"
chk "no prior statusLine: no previous-statusline.json" absent "$C3/claude-statusline/previous-statusline.json"
chk "no prior statusLine: backup of the original" backup_matching "$C3" "$WORK/s3.orig"
inst -- --uninstall --config-dir "$C3"
rc_is "no prior statusLine: uninstall exit 0" 0
chk "no prior statusLine: statusLine key absent after uninstall" py no-key "$C3/settings.json" statusLine
chk "no prior statusLine: settings equal the original after uninstall" py equal "$WORK/s3.orig" "$C3/settings.json"
chk "no prior statusLine: install folder removed" absent "$C3/claude-statusline"

# ---------------------------------------------------------------- invalid settings.json
printf '# --- invalid settings.json\n'
C4="$WORK/c4"
mkdir -p "$C4"
printf '{"model": "opus",,}\n' > "$C4/settings.json"
cp "$C4/settings.json" "$WORK/s4.orig"
inst -- --config-dir "$C4"
rc_is "invalid JSON: install exits 1" 1
chk "invalid JSON: settings.json byte-identical" same_bytes "$WORK/s4.orig" "$C4/settings.json"
chk "invalid JSON: no install folder" absent "$C4/claude-statusline"
chk "invalid JSON: no backup" backups_are "$C4" 0

printf '[1, 2, 3]\n' > "$C4/settings.json"
cp "$C4/settings.json" "$WORK/s4b.orig"
inst -- --config-dir "$C4"
rc_is "non-object JSON: install exits 1" 1
chk "non-object JSON: settings.json byte-identical" same_bytes "$WORK/s4b.orig" "$C4/settings.json"
chk "non-object JSON: no install folder" absent "$C4/claude-statusline"

C4U="$WORK/c4u"
inst -- --config-dir "$C4U"
rc_is "invalid JSON on uninstall: setup install exit 0" 0
printf '{"statusLine": \n' > "$C4U/settings.json"
cp "$C4U/settings.json" "$WORK/s4u.orig"
inst -- --uninstall --config-dir "$C4U"
rc_is "invalid JSON: uninstall exits 1" 1
chk "invalid JSON: uninstall leaves settings.json byte-identical" same_bytes "$WORK/s4u.orig" "$C4U/settings.json"
chk "invalid JSON: uninstall leaves the installed scripts" installed_ok "$C4U"

# ---------------------------------------------------------------- --dry-run
printf '# --- dry run\n'
C5="$WORK/c5/.claude"
inst -- --dry-run --config-dir "$C5"
rc_is "dry run (fresh): exit 0" 0
nonempty_out "dry run (fresh): prints a plan"
chk "dry run (fresh): config dir not even created" absent "$C5"

C6="$WORK/c6"
mkdir -p "$C6"
cp "$WORK/s2.orig" "$C6/settings.json"
inst -- --config-dir "$C6" --dry-run
rc_is "dry run (foreign): exit 0" 0
chk "dry run (foreign): settings.json byte-identical" same_bytes "$WORK/s2.orig" "$C6/settings.json"
chk "dry run (foreign): no install folder" absent "$C6/claude-statusline"
chk "dry run (foreign): no backup" backups_are "$C6" 0

C7="$WORK/c7"
inst -- --config-dir "$C7"
rc_is "dry-run uninstall: setup install exit 0" 0
cp "$C7/settings.json" "$WORK/s7.after"
make_cache
inst -- --uninstall --dry-run --config-dir "$C7"
rc_is "dry-run uninstall: exit 0" 0
chk "dry-run uninstall: settings.json byte-identical" same_bytes "$WORK/s7.after" "$C7/settings.json"
chk "dry-run uninstall: installed scripts kept" installed_ok "$C7"
chk "dry-run uninstall: no backup" backups_are "$C7" 0
chk "dry-run uninstall: cache file kept" present "$CACHE_D/limits-0123456789ab.json"
inst -- --uninstall --config-dir "$C7"
rc_is "real uninstall after dry run: exit 0" 0
chk "real uninstall after dry run: statusLine removed" py no-key "$C7/settings.json" statusLine
chk "real uninstall after dry run: install folder removed" absent "$C7/claude-statusline"

# ---------------------------------------------------------------- paths with spaces
printf '# --- config dir with spaces\n'
C8="$WORK/dir with spaces/my .claude"
EXP8=$(py quote "$C8/claude-statusline/statusline.sh")
inst -- --config-dir "$C8"
rc_is "spaces: install exit 0" 0
chk "spaces: statusLine command is shell-quoted" py fresh-entry "$C8/settings.json" "$EXP8"
chk "spaces: scripts installed" installed_ok "$C8"
chk "spaces: installed command renders a payload" render "$C8/settings.json"
inst -- --uninstall --config-dir "$C8"
rc_is "spaces: uninstall exit 0" 0
chk "spaces: statusLine removed" py no-key "$C8/settings.json" statusLine
chk "spaces: install folder removed" absent "$C8/claude-statusline"

# ---------------------------------------------------------------- config dir from the environment
printf '# --- config dir from the environment\n'
C9="$WORK/c9"
EXP9=$(py quote "$C9/claude-statusline/statusline.sh")
inst CLAUDE_CONFIG_DIR="$C9" --
rc_is "CLAUDE_CONFIG_DIR: install exit 0" 0
chk "CLAUDE_CONFIG_DIR: honoured without --config-dir" py fresh-entry "$C9/settings.json" "$EXP9"
chk "CLAUDE_CONFIG_DIR: scripts installed there" installed_ok "$C9"
chk "CLAUDE_CONFIG_DIR: \$HOME/.claude untouched" absent "$HOME/.claude"
inst CLAUDE_CONFIG_DIR="$C9" -- --uninstall
rc_is "CLAUDE_CONFIG_DIR: uninstall exit 0" 0
chk "CLAUDE_CONFIG_DIR: uninstall honours it" absent "$C9/claude-statusline"

C10="$WORK/c10"
EXP10=$(py quote "$C10/claude-statusline/statusline.sh")
inst -u CLAUDE_CONFIG_DIR CLAUDE_CODE_CONFIG_DIR="$C10" --
rc_is "CLAUDE_CODE_CONFIG_DIR: install exit 0" 0
chk "CLAUDE_CODE_CONFIG_DIR: honoured when CLAUDE_CONFIG_DIR is unset" py fresh-entry "$C10/settings.json" "$EXP10"

H2="$WORK/home2"
mkdir -p "$H2"
EXPH=$(py quote "$H2/.claude/claude-statusline/statusline.sh")
inst -u CLAUDE_CONFIG_DIR HOME="$H2" --
rc_is "default: install exit 0" 0
chk "default: falls back to \$HOME/.claude" py fresh-entry "$H2/.claude/settings.json" "$EXPH"
inst -u CLAUDE_CONFIG_DIR HOME="$H2" -- --uninstall
rc_is "default: uninstall exit 0" 0
chk "default: install folder removed" absent "$H2/.claude/claude-statusline"

# ---------------------------------------------------------------- our existing entry
printf '# --- reinstall over our own entry\n'
C11="$WORK/c11"
EXP11=$(py quote "$C11/claude-statusline/statusline.sh")
WANT11=$(python3 -c 'import json, sys; print(json.dumps({"type": "command", "command": sys.argv[1], "padding": 1, "refreshInterval": 5}))' "$EXP11")
inst -- --config-dir "$C11"
rc_is "refreshInterval: setup install exit 0" 0
py update-statusline "$C11/settings.json" '{"refreshInterval": 5, "padding": 1}'
cp "$C11/settings.json" "$WORK/s11.edited"
inst -- --config-dir "$C11"
rc_is "refreshInterval: reinstall exit 0" 0
chk "refreshInterval: kept on reinstall" py key-equals "$C11/settings.json" statusLine "$WANT11"
chk "refreshInterval: settings.json unchanged" same_bytes "$WORK/s11.edited" "$C11/settings.json"
chk "refreshInterval: no backup when nothing changes" backups_are "$C11" 0

py update-statusline "$C11/settings.json" '{"command": "sh /old/place/claude-statusline/statusline.sh"}'
cp "$C11/settings.json" "$WORK/s11.stale"
inst -- --config-dir "$C11"
rc_is "stale path: reinstall exit 0" 0
chk "stale path: command updated to the new location" py ours "$C11/settings.json" "$EXP11"
chk "stale path: refreshInterval and padding kept" py key-equals "$C11/settings.json" statusLine "$WANT11"
chk "stale path: our old entry is not saved as previous" absent "$C11/claude-statusline/previous-statusline.json"
chk "stale path: backup of the changed file" backup_matching "$C11" "$WORK/s11.stale"

# ---------------------------------------------------------------- previous kept on re-replace
printf '# --- previous-statusline.json is never overwritten\n'
C12="$WORK/c12"
mkdir -p "$C12"
printf '{"statusLine": {"type": "command", "command": "echo first"}}\n' > "$C12/settings.json"
inst -- --config-dir "$C12"
rc_is "previous kept: first install exit 0" 0
py set-statusline "$C12/settings.json" '{"type": "command", "command": "echo second"}'
inst -- --config-dir "$C12"
rc_is "previous kept: install over a second foreign value exit 0" 0
if python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if d == {"type": "command", "command": "echo first"} else 1)' \
    "$C12/claude-statusline/previous-statusline.json" > "$WORK/chk.out" 2>&1; then
    pass "previous kept: exact first value"
else
    fail "previous kept: exact first value" "$(cat "$C12/claude-statusline/previous-statusline.json" 2>&1)"
fi

# ---------------------------------------------------------------- foreign at uninstall
printf '# --- uninstall leaves a foreign statusLine alone\n'
C13="$WORK/c13"
inst -- --config-dir "$C13"
rc_is "foreign at uninstall: setup install exit 0" 0
py set-statusline "$C13/settings.json" '{"type": "command", "command": "echo mine"}'
cp "$C13/settings.json" "$WORK/s13.before"
inst -- --uninstall --config-dir "$C13"
rc_is "foreign at uninstall: exit 0" 0
nonempty_out "foreign at uninstall: prints a notice"
chk "foreign at uninstall: settings.json unchanged" same_bytes "$WORK/s13.before" "$C13/settings.json"
chk "foreign at uninstall: scripts still removed" absent "$C13/claude-statusline"

# ---------------------------------------------------------------- never rm -rf
printf '# --- uninstall removes only its own files\n'
C14="$WORK/c14"
inst -- --config-dir "$C14"
rc_is "own files: setup install exit 0" 0
printf 'keep me\n' > "$C14/claude-statusline/notes.txt"
make_cache
printf 'keep me\n' > "$CACHE_D/keep.txt"
inst -- --uninstall --config-dir "$C14"
rc_is "own files: uninstall exit 0" 0
chk "own files: unrelated file in the install folder kept" present "$C14/claude-statusline/notes.txt"
chk "own files: statusline.py removed" absent "$C14/claude-statusline/statusline.py"
chk "own files: statusline.sh removed" absent "$C14/claude-statusline/statusline.sh"
chk "own files: cache limits files removed" absent "$CACHE_D/limits-0123456789ab.json"
chk "own files: unrelated file in the cache dir kept" present "$CACHE_D/keep.txt"
rm -f "$CACHE_D/keep.txt"
rmdir "$CACHE_D" 2>/dev/null

# ---------------------------------------------------------------- backup name collision
printf '# --- backups never overwrite each other\n'
C15="$WORK/c15"
mkdir -p "$C15"
printf '{"a": 1}\n' > "$C15/settings.json"
cp "$C15/settings.json" "$WORK/s15.orig"
for stamp in $(py stamps -2 30); do
    printf 'decoy\n' > "$C15/$BAK_GLOB$stamp"
done
printf 'decoy\n' > "$WORK/decoy"
DECOYS=$(count_backups "$C15")
inst -- --config-dir "$C15"
rc_is "backup collision: install exit 0" 0
DECOYS_OK=1
for f in "$C15/$BAK_GLOB"*; do
    case $f in
        *-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
            cmp -s "$f" "$WORK/decoy" || DECOYS_OK=0 ;;
    esac
done
if [ "$DECOYS_OK" = 1 ]; then
    pass "backup collision: existing backups untouched"
else
    fail "backup collision: existing backups untouched" "$(ls -A "$C15")"
fi
chk "backup collision: one new backup" backups_are "$C15" "$((DECOYS + 1))"
chk "backup collision: new backup holds the original" backup_matching "$C15" "$WORK/s15.orig"
chk "backup collision: names are ...-YYYYmmddHHMMSS[-N]" backup_names_ok "$C15"

# ---------------------------------------------------------------- any cwd
printf '# --- runnable from any directory\n'
C16="$WORK/c16"
EXP16=$(py quote "$C16/claude-statusline/statusline.sh")
(
    cd "$ROOT" || exit 97
    exec sh ./install.sh --config-dir "$C16"
) > "$WORK/out" 2>&1 < /dev/null
RC=$?
OUT=$(cat "$WORK/out")
rc_is "relative path from the repo: install exit 0" 0
chk "relative path from the repo: entry written" py fresh-entry "$C16/settings.json" "$EXP16"
chk "relative path from the repo: scripts installed" installed_ok "$C16"
inst -C / -- --uninstall --config-dir "$C16"
rc_is "from /: uninstall exit 0" 0
chk "from /: install folder removed" absent "$C16/claude-statusline"

# ---------------------------------------------------------------- arguments and errors
printf '# --- arguments and errors\n'
C17="$WORK/c17"
inst -- --bogus --config-dir "$C17"
rc_is "unknown flag: exit 1" 1
chk "unknown flag: nothing created" absent "$C17"

inst -- --help --config-dir "$C17"
rc_is "--help: exit 0" 0
has "--help: mentions --uninstall" "--uninstall"
has "--help: mentions --config-dir" "--config-dir"
has "--help: mentions --dry-run" "--dry-run"
chk "--help: nothing created" absent "$C17"
inst -- -h
rc_is "-h: exit 0" 0

mkdir -p "$WORK/lonely"
cp "$INSTALL" "$WORK/lonely/install.sh"
C18="$WORK/c18"
(
    exec sh "$WORK/lonely/install.sh" --config-dir "$C18"
) > "$WORK/out" 2>&1 < /dev/null
RC=$?
OUT=$(cat "$WORK/out")
rc_is "missing source files: exit 1" 1
chk "missing source files: nothing installed" absent "$C18/claude-statusline"
chk "missing source files: no settings.json written" absent "$C18/settings.json"

FAKEBIN="$WORK/fakebin"
mkdir -p "$FAKEBIN"
printf '#!/bin/sh\nexit 1\n' > "$FAKEBIN/python3"
chmod 755 "$FAKEBIN/python3"
C19="$WORK/c19"
mkdir -p "$C19"
printf '{"model": "opus"}\n' > "$C19/settings.json"
cp "$C19/settings.json" "$WORK/s19.orig"
inst PATH="$FAKEBIN:$PATH" -- --config-dir "$C19"
rc_is "unusable python3: exit 1" 1
chk "unusable python3: settings.json byte-identical" same_bytes "$WORK/s19.orig" "$C19/settings.json"
chk "unusable python3: nothing installed" absent "$C19/claude-statusline"

# ---------------------------------------------------------------- global
chk "the decoy CLAUDE_CONFIG_DIR was never used" absent "$DECOY"
chk "\$HOME/.claude was never created" absent "$HOME/.claude"

# ---------------------------------------------------------------- summary
printf '1..%d\n' "$T_NUM"
if [ "$T_FAIL" -eq 0 ]; then
    printf '# install-test: all %d checks passed\n' "$T_NUM"
    exit 0
fi
printf '# install-test: %d of %d checks FAILED\n' "$T_FAIL" "$T_NUM"
exit 1
