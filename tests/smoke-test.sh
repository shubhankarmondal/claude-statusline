#!/bin/sh
# shellcheck disable=SC2012,SC2329
# SC2012: `ls -l` is the portable way to read file modes (stat flags differ
# between GNU and BSD). SC2329: cleanup() is called through `trap`.
#
# Smoke test for claude-statusline.
#
# Feeds sample payloads (tests/fixtures/*.json) to statusline.sh on stdin and
# checks the rendered line against the documented format. Runs in a throwaway
# HOME, TMPDIR and config dir, so it never touches your real Claude Code setup.
#
# Usage: sh tests/smoke-test.sh        (from any directory; POSIX sh, dash OK)
# Output is TAP-like; the exit status is 1 if any check fails.

set -u

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd -P) || exit 1
FIX="$TEST_DIR/fixtures"

for f in statusline.py statusline.sh; do
    if [ ! -f "$ROOT/$f" ]; then
        printf 'Bail out! %s not found in %s\n' "$f" "$ROOT"
        exit 1
    fi
done
if ! command -v python3 >/dev/null 2>&1; then
    printf 'Bail out! python3 not found on PATH\n'
    exit 1
fi
PY_ABS=$(command -v python3)

WORK=$(mktemp -d "${TMPDIR:-/tmp}/claude-statusline-smoke.XXXXXX") || {
    printf 'Bail out! mktemp failed\n'
    exit 1
}
WORK=$(CDPATH='' cd -- "$WORK" && pwd -P) || exit 1
cleanup() {
    if [ -n "${WORK:-}" ] && [ -d "$WORK" ]; then
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# ---------------------------------------------------------------- isolation
HOME="$WORK/home"
TMPDIR="$WORK/tmp"
mkdir -p "$HOME" "$TMPDIR"
export HOME TMPDIR
unset CLAUDE_CONFIG_DIR CLAUDE_CODE_CONFIG_DIR \
    CLAUDE_STATUSLINE_ASCII CLAUDE_STATUSLINE_NO_COLOR \
    CLAUDE_STATUSLINE_CACHE_TTL CLAUDE_STATUSLINE_MODEL_LIMITS \
    CLAUDE_STATUSLINE_PROFILE CLAUDE_STATUSLINE_GIT CLAUDE_STATUSLINE_PYTHON \
    CLAUDE_STATUSLINE_DEBUG CLAUDE_STATUSLINE_NOW CLAUDE_STATUSLINE_ACCOUNT COLUMNS
# Keep git hermetic: no inherited repo, no user/system config, and never
# discover a repository above the scratch directory.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
    GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
    XDG_CONFIG_HOME
GIT_CONFIG_NOSYSTEM=1
GIT_CEILING_DIRECTORIES=$WORK
export GIT_CONFIG_NOSYSTEM GIT_CEILING_DIRECTORIES
NO_COLOR=1
CLAUDE_STATUSLINE_NOW=1750000000
export NO_COLOR CLAUDE_STATUSLINE_NOW
cd "$WORK" || exit 1

UIDN=$(id -u)
ESC=$(printf '\033')

# ---------------------------------------------------------------- helpers
T_NUM=0
T_FAIL=0
T_SKIP=0
RC=0
OUT=''
: > "$WORK/out"
: > "$WORK/err"

pass() {
    T_NUM=$((T_NUM + 1))
    printf 'ok %d - %s\n' "$T_NUM" "$1"
}

# fail DESC [DETAIL]: report a failure plus the last run's output.
fail() {
    T_NUM=$((T_NUM + 1))
    T_FAIL=$((T_FAIL + 1))
    printf 'not ok %d - %s\n' "$T_NUM" "$1"
    if [ $# -ge 2 ]; then
        printf '#   %s\n' "$2"
    fi
    printf '#   exit status: %s\n' "$RC"
    printf '%s\n' "$OUT" | LC_ALL=C sed -e "s/$ESC/<ESC>/g" -e 's/^/#   stdout: /'
    if [ -s "$WORK/err" ]; then
        LC_ALL=C sed -e "s/$ESC/<ESC>/g" -e 's/^/#   stderr: /' "$WORK/err" | head -n 40
    fi
}

skip() {
    T_NUM=$((T_NUM + 1))
    T_SKIP=$((T_SKIP + 1))
    printf 'ok %d # SKIP %s (%s)\n' "$T_NUM" "$1" "$2"
}

# run_sl PAYLOAD [-C DIR] [-u NAME] [NAME=VALUE]...
# Runs `sh statusline.sh < PAYLOAD` in a subshell with the given cwd and
# environment changes. Sets RC and OUT; stderr goes to $WORK/err.
# shellcheck disable=SC2163
run_sl() {
    rs_payload=$1
    shift
    (
        while [ $# -gt 0 ]; do
            case $1 in
                -C) cd "$2" || exit 97; shift 2 ;;
                -u) unset "$2"; shift 2 ;;
                *=*) export "$1"; shift ;;
                *) printf 'run_sl: bad argument %s\n' "$1" >&2; exit 98 ;;
            esac
        done
        exec sh "$ROOT/statusline.sh" < "$rs_payload"
    ) > "$WORK/out" 2> "$WORK/err"
    RC=$?
    OUT=$(cat "$WORK/out")
}

# fx FIXTURE DIR: copy a fixture with __CWD__ replaced by DIR; sets P.
P_N=0
P=''
fx() {
    P_N=$((P_N + 1))
    P="$WORK/payload-$P_N.json"
    sed "s|__CWD__|$2|g" "$FIX/$1" > "$P"
}

# mk: write stdin to a new payload file; sets P.
mk() {
    P_N=$((P_N + 1))
    P="$WORK/payload-$P_N.json"
    cat > "$P"
}

# cache_key CONFIG_DIR: the spec's per-profile cache key.
cache_key() {
    python3 -c 'import hashlib, os, sys; print(hashlib.sha256(os.path.normpath(sys.argv[1]).encode()).hexdigest()[:12])' "$1"
}
KEY_DEFAULT=$(cache_key "$HOME/.claude")

# fresh_tmp: point TMPDIR at a new empty directory (one per cache scenario).
# Sets CACHE_D (this uid's cache dir) and CF (the default profile's file).
TMP_N=0
CACHE_D=''
CF=''
fresh_tmp() {
    TMP_N=$((TMP_N + 1))
    TMPDIR="$WORK/tmp$TMP_N"
    mkdir -p "$TMPDIR"
    export TMPDIR
    CACHE_D="$TMPDIR/claude-statusline-$UIDN"
    CF="$CACHE_D/limits-$KEY_DEFAULT.json"
}

# inode PATH: inode number of PATH (empty if missing).
inode() {
    ls -i "$1" 2>/dev/null | awk '{print $1}'
}

has() {
    case $OUT in
        *"$2"*) pass "$1" ;;
        *) fail "$1" "expected substring: $2" ;;
    esac
}

lacks() {
    case $OUT in
        *"$2"*) fail "$1" "unexpected substring: $2" ;;
        *) pass "$1" ;;
    esac
}

is_line() {
    if [ "$OUT" = "$2" ]; then
        pass "$1"
    else
        fail "$1" "expected line: $2"
    fi
}

# sane DESC: exit status 0 and exactly one non-empty, newline-terminated line.
sane() {
    sn_lines=$(wc -l < "$WORK/out" | tr -d ' ')
    sn_last=$(tail -c 1 "$WORK/out" | od -An -tx1 | tr -d ' ')
    if [ "$RC" -ne 0 ]; then
        fail "$1" "expected exit status 0"
    elif [ -z "$OUT" ]; then
        fail "$1" "expected non-empty output"
    elif [ "$sn_lines" != 1 ] || [ "$sn_last" != 0a ]; then
        fail "$1" "expected exactly one newline-terminated line (lines=$sn_lines, last byte=$sn_last)"
    else
        pass "$1"
    fi
}

# ascii_printable DESC: stdout is only bytes 0x20-0x7e plus newline.
ascii_printable() {
    ap_n=$(LC_ALL=C tr -d '\040-\176\n' < "$WORK/out" | wc -c | tr -d ' ')
    if [ "$ap_n" -eq 0 ]; then
        pass "$1"
    else
        fail "$1" "found $ap_n byte(s) outside printable ASCII"
    fi
}

# ascii_7bit DESC: stdout has no byte >= 0x80 (escape sequences allowed).
ascii_7bit() {
    a7_n=$(LC_ALL=C tr -d '\000-\177' < "$WORK/out" | wc -c | tr -d ' ')
    if [ "$a7_n" -eq 0 ]; then
        pass "$1"
    else
        fail "$1" "found $a7_n byte(s) >= 0x80"
    fi
}

# stripped_is DESC LINE: stdout with ANSI SGR sequences removed equals LINE.
stripped_is() {
    si_text=$(LC_ALL=C sed "s/$ESC\[[0-9;]*m//g" "$WORK/out")
    if [ "$si_text" = "$2" ]; then
        pass "$1"
    else
        fail "$1" "expected after stripping colours: $2"
    fi
}

stderr_empty() {
    if [ -s "$WORK/err" ]; then
        fail "$1" "expected empty stderr"
    else
        pass "$1"
    fi
}

# max_len DESC N: visible length (bytes; ASCII mode) of the line is <= N.
max_len() {
    ml_n=$(printf '%s' "$OUT" | LC_ALL=C wc -c | tr -d ' ')
    if [ "$ml_n" -le "$2" ]; then
        pass "$1"
    else
        fail "$1" "line is $ml_n chars, expected <= $2"
    fi
}

# Expected renderings (NO_COLOR, now = 1750000000) for full.json.
LINE_FULL='📂 myproj  ★ Fable 5.2 · xhigh  |  🧠 Context [████░░░░░░] 43%  |  ⏳ Claude Limits - 5H: 23% ↻ 2h 5m, 7D: 61% ↻ 3d 3h, Fable 7D: 12% ↻ 3d 3h'
LINE_FULL_ASCII='myproj  Fable 5.2 (xhigh)  |  ctx [####------] 43%  |  limits 5H: 23% (2h 5m), 7D: 61% (3d 3h), Fable 7D: 12% (3d 3h)'

mkdir -p "$WORK/myproj" "$WORK/w" "$WORK/emptycase" "$WORK/garbagecase" \
    "$WORK/blankcase" "$WORK/arraycase" "$WORK/nullcase" "$WORK/odd"

printf '# repo: %s\n' "$ROOT"

# ---------------------------------------------------------------- --version
printf '# --- version\n'
OUT=$(python3 "$ROOT/statusline.py" --version 2> "$WORK/err")
RC=$?
is_line "statusline.py --version prints the version" "claude-statusline 1.0.0"

# ---------------------------------------------------------------- full payload
printf '# --- full payload\n'
fresh_tmp
fx full.json "$WORK/myproj"
P_FULL=$P
fx no-limits.json "$WORK/myproj"
P_NOLIM=$P

run_sl "$P_FULL"
sane "full payload: exit 0, one line"
has "full: folder segment" "📂 myproj"
has "full: model and effort" "★ Fable 5.2 · xhigh"
has "full: model name" "Fable 5.2"
has "full: effort level" "xhigh"
has "full: context bar from used_percentage 42.6 -> 43%" "🧠 Context [████░░░░░░] 43%"
has "full: 43%" "43%"
has "full: limits label" "⏳ Claude Limits - "
has "full: Claude Limits" "Claude Limits"
has "full: 5H window with countdown" "5H: 23% ↻ 2h 5m"
has "full: 7D window with countdown" "7D: 61% ↻ 3d 3h"
has "full: Fable 7D window for the active model" "Fable 7D: 12% ↻ 3d 3h"
lacks "full: Opus 7D hidden by default (MODEL_LIMITS=current)" "Opus 7D"
lacks "full: used_percentage wins over current_usage tokens (10%)" "] 10%"
lacks "full: no git segment outside a repository" "⎇"
lacks "full: no profile label for the default config dir" "◆"
lacks "full: no ANSI escapes with NO_COLOR=1" "$ESC"
is_line "full: whole line matches the documented example" "$LINE_FULL"
stderr_empty "full: nothing on stderr"

run_sl "$P_FULL" CLAUDE_STATUSLINE_ASCII=1
sane "ascii: exit 0, one line"
is_line "ascii: whole line matches the documented example" "$LINE_FULL_ASCII"
ascii_printable "ascii: output is pure printable ASCII"
has "ascii: context bar" "ctx [####------] 43%"
has "ascii: 5H window" "limits 5H: 23% (2h 5m)"

run_sl "$P_FULL" CLAUDE_STATUSLINE_ASCII=Yes
has "ascii: truthy values are case-insensitive (Yes)" "ctx [####------] 43%"
run_sl "$P_FULL" CLAUDE_STATUSLINE_ASCII=off
has "ascii: falsy value keeps unicode (off)" "🧠 Context"
run_sl "$P_FULL" CLAUDE_STATUSLINE_ASCII=maybe
has "ascii: unrecognised value uses the default (unicode)" "🧠 Context"

# ---------------------------------------------------------------- per-model windows
printf '# --- per-model weekly windows\n'
run_sl "$P_FULL" CLAUDE_STATUSLINE_MODEL_LIMITS=all
has "model limits=all: Opus 7D shown" "Opus 7D: 30%"
has "model limits=all: per-model windows sorted by name" "Fable 7D: 12% ↻ 3d 3h, Opus 7D: 30% ↻ 3d 3h"
run_sl "$P_FULL" CLAUDE_STATUSLINE_MODEL_LIMITS=off
lacks "model limits=off: no Fable 7D" "Fable 7D"
lacks "model limits=off: no Opus 7D" "Opus 7D"
has "model limits=off: 5H and 7D still shown" "⏳ Claude Limits - 5H: 23% ↻ 2h 5m, 7D: 61% ↻ 3d 3h"
run_sl "$P_FULL" CLAUDE_STATUSLINE_MODEL_LIMITS=current
is_line "model limits=current: same as default" "$LINE_FULL"

fresh_tmp
mk <<EOF
{"cwd": "$WORK/myproj", "model": {"id": "claude-opus-4-1"},
 "rate_limits": {"seven_day": {"used_percentage": 61.4, "resets_at": 1750270000},
                 "seven_day_fable": {"used_percentage": 12.0, "resets_at": 1750270000},
                 "seven_day_opus": {"used_percentage": 30.0, "resets_at": 1750270000}}}
EOF
run_sl "$P"
has "model falls back to model.id" "★ claude-opus-4-1"
has "family from model.id: Opus 7D shown" "Opus 7D: 30% ↻ 3d 3h"
lacks "family from model.id: Fable 7D hidden" "Fable 7D"

fresh_tmp
mk <<EOF
{"cwd": "$WORK/myproj", "model": {"id": "claude-zeta-1", "display_name": "Zeta One"},
 "rate_limits": {"seven_day_zeta": {"used_percentage": 5, "resets_at": 1750270000},
                 "seven_day_fable": {"used_percentage": 12.0, "resets_at": 1750270000}}}
EOF
run_sl "$P"
has "unknown family: token after claude- selects seven_day_zeta, title-cased" "Zeta 7D: 5% ↻ 3d 3h"
lacks "unknown family: other per-model windows hidden" "Fable 7D"

# ---------------------------------------------------------------- payload fields
printf '# --- payload fields\n'
fresh_tmp
mk <<EOF
{"cwd": "$WORK/b1", "workspace": {"current_dir": "$WORK/a1"}}
EOF
run_sl "$P"
is_line "workspace.current_dir is preferred over cwd" "📂 a1"

mk <<EOF
{"cwd": "$HOME"}
EOF
run_sl "$P"
is_line "home directory shows as ~" "📂 ~"

mk <<'EOF'
{"cwd": "/"}
EOF
run_sl "$P"
is_line "root directory shows as /" "📂 /"

mk <<'EOF'
{"cwd": "/nonexistent-claude-statusline-dir/caf\u00e9", "model": {"display_name": "Fable 5.2"}}
EOF
run_sl "$P"
is_line "non-existent cwd: no git, unicode name kept" "📂 café  ★ Fable 5.2"
run_sl "$P" CLAUDE_STATUSLINE_ASCII=1
is_line "ascii: non-ASCII characters in the folder become ?" "caf?  Fable 5.2"
ascii_printable "ascii: non-ASCII folder name still yields pure ASCII"

fx context-tokens.json "$WORK/myproj"
run_sl "$P"
sane "context from tokens: exit 0, one line"
has "context from current_usage tokens (86000/200000 -> 43%)" "🧠 Context [████░░░░░░] 43%"
run_sl "$P" CLAUDE_STATUSLINE_ASCII=1
has "ascii: context from tokens" "ctx [####------] 43%"

mk <<EOF
{"cwd": "$WORK/myproj", "context_window": {"used_percentage": null, "context_window_size": 200000,
 "current_usage": {"input_tokens": 50000, "cache_creation_input_tokens": 30000, "cache_read_input_tokens": 6000}}}
EOF
run_sl "$P"
is_line "null used_percentage falls back to tokens" "📂 myproj  |  🧠 Context [████░░░░░░] 43%"

mk <<EOF
{"cwd": "$WORK/myproj", "context_window": {"used_percentage": 104.6}}
EOF
run_sl "$P"
is_line "context above 100% keeps a full bar" "📂 myproj  |  🧠 Context [██████████] 105%"

fresh_tmp
fx odd-types.json "$WORK/odd"
run_sl "$P"
sane "odd field types: exit 0, one line"
is_line "odd field types: invalid windows and context ignored, null resets_at -> no countdown" \
    "📂 odd  ★ Fable 5.2  |  ⏳ Claude Limits - Fable 7D: 12%"

# ---------------------------------------------------------------- robustness
printf '# --- robustness\n'
fresh_tmp
run_sl "$FIX/minimal.json" -C "$WORK/emptycase"
sane "{} payload: exit 0, one line"
is_line "{} payload: folder from the process cwd" "📂 emptycase"

printf 'this is {not json' > "$WORK/garbage.txt"
run_sl "$WORK/garbage.txt" -C "$WORK/garbagecase"
sane "garbage stdin: exit 0, one line"
has "garbage stdin: folder still shown" "garbagecase"
stderr_empty "garbage stdin: nothing on stderr without CLAUDE_STATUSLINE_DEBUG"

run_sl "$WORK/garbage.txt" -C "$WORK/garbagecase" CLAUDE_STATUSLINE_DEBUG=1
sane "garbage stdin with CLAUDE_STATUSLINE_DEBUG=1: exit 0, one line"

: > "$WORK/empty.txt"
run_sl "$WORK/empty.txt" -C "$WORK/blankcase"
sane "empty stdin: exit 0, one line"
has "empty stdin: folder still shown" "blankcase"

printf '[1, 2, 3]\n' > "$WORK/array.json"
run_sl "$WORK/array.json" -C "$WORK/arraycase"
sane "JSON array stdin: exit 0, one line"
is_line "JSON array stdin: treated as {}" "📂 arraycase"

printf '{"cwd": "\377\376", "model": {"display_name": "\377"}}\n' > "$WORK/badutf8.json"
run_sl "$WORK/badutf8.json" -C "$WORK/emptycase"
sane "invalid UTF-8 stdin: exit 0, one line"

run_sl "$FIX/nulls.json" -C "$WORK/nullcase"
sane "all-null fields: exit 0, one line"
is_line "all-null fields: only the folder" "📂 nullcase"

run_sl "$P_FULL" LC_ALL=C
sane "LC_ALL=C: exit 0, one line"

# ---------------------------------------------------------------- colours
printf '# --- colours\n'
fresh_tmp
run_sl "$P_FULL" -u NO_COLOR
sane "colour: exit 0, one line"
has "colour: ESC present when NO_COLOR is unset" "${ESC}["
has "colour: folder cyan (36)" "${ESC}[36m"
has "colour: model magenta (35)" "${ESC}[35m"
has "colour: context green (32) below 50%" "${ESC}[32m"
has "colour: limits bright blue (94)" "${ESC}[94m"
has "colour: reset (0)" "${ESC}[0m"
stripped_is "colour: text without escapes equals the NO_COLOR line" "$LINE_FULL"

run_sl "$P_FULL" NO_COLOR=
has "colour: empty NO_COLOR does not disable colour" "${ESC}["
run_sl "$P_FULL" -u NO_COLOR CLAUDE_STATUSLINE_NO_COLOR=TRUE
lacks "colour: CLAUDE_STATUSLINE_NO_COLOR=TRUE disables colour" "$ESC"
run_sl "$P_FULL" -u NO_COLOR CLAUDE_STATUSLINE_NO_COLOR=0
has "colour: CLAUDE_STATUSLINE_NO_COLOR=0 keeps colour" "${ESC}["
run_sl "$P_FULL" NO_COLOR=1
lacks "colour: NO_COLOR=1 disables colour" "$ESC"

run_sl "$P_FULL" -u NO_COLOR CLAUDE_STATUSLINE_ASCII=1
ascii_7bit "colour + ascii: output stays 7-bit"
stripped_is "colour + ascii: text without escapes equals the ASCII line" "$LINE_FULL_ASCII"

fresh_tmp
mk <<EOF
{"cwd": "$WORK/myproj", "context_window": {"used_percentage": 55}}
EOF
run_sl "$P" -u NO_COLOR
has "colour: context yellow (33) at 50-70%" "${ESC}[33m"
stripped_is "context 55%: bar" "📂 myproj  |  🧠 Context [█████░░░░░] 55%"

mk <<EOF
{"cwd": "$WORK/myproj", "context_window": {"used_percentage": 75}}
EOF
run_sl "$P" -u NO_COLOR
has "colour: context red (31) above 70%" "${ESC}[31m"
stripped_is "context 75%: bar" "📂 myproj  |  🧠 Context [███████░░░] 75%"

fresh_tmp
mk <<EOF
{"cwd": "$WORK/myproj", "rate_limits": {"five_hour": {"used_percentage": 96, "resets_at": 1750007500},
 "seven_day": {"used_percentage": 85, "resets_at": 1750270000}}}
EOF
run_sl "$P" -u NO_COLOR
has "colour: window pct red (31) at >= 95" "${ESC}[31m96%"
has "colour: window pct yellow (33) at >= 80" "${ESC}[33m85%"
stripped_is "high usage windows: text" "📂 myproj  |  ⏳ Claude Limits - 5H: 96% ↻ 2h 5m, 7D: 85% ↻ 3d 3h"

# ---------------------------------------------------------------- git
printf '# --- git\n'
REPO="$WORK/repo"
GIT_OK=0
if command -v git >/dev/null 2>&1; then
    if git -c init.defaultBranch=main init -q "$REPO" >/dev/null 2>&1 &&
        git -C "$REPO" symbolic-ref HEAD refs/heads/main &&
        git -C "$REPO" config user.email "smoke-test@example.com" &&
        git -C "$REPO" config user.name "Smoke Test" &&
        git -C "$REPO" config commit.gpgsign false &&
        printf 'hello\n' > "$REPO/a.txt" &&
        git -C "$REPO" add a.txt &&
        git -C "$REPO" commit -q -m init &&
        git init -q --bare "$WORK/origin.git" >/dev/null 2>&1 &&
        git -C "$REPO" remote add origin "$WORK/origin.git" &&
        git -C "$REPO" push -q -u origin main >/dev/null 2>&1; then
        GIT_OK=1
    else
        RC=1
        OUT='(git repository setup failed)'
        fail "git: test repository setup"
    fi
fi

if [ "$GIT_OK" = 1 ]; then
    fresh_tmp
    fx full.json "$REPO"
    P_REPO=$P

    run_sl "$P_REPO"
    sane "git clean: exit 0, one line"
    has "git clean: branch without dirty marker" "⎇ main  ★ Fable 5.2"
    run_sl "$P_REPO" CLAUDE_STATUSLINE_ASCII=1
    has "git clean (ascii): git:main" "git:main  Fable 5.2"
    is_line "git clean (ascii): whole line" \
        "repo  git:main  Fable 5.2 (xhigh)  |  ctx [####------] 43%  |  limits 5H: 23% (2h 5m), 7D: 61% (3d 3h), Fable 7D: 12% (3d 3h)"
    ascii_printable "git clean (ascii): pure printable ASCII"

    printf 'new\n' > "$REPO/untracked.txt"
    run_sl "$P_REPO"
    has "git dirty: untracked file -> main*" "⎇ main*  ★ Fable 5.2"
    run_sl "$P_REPO" CLAUDE_STATUSLINE_ASCII=1
    has "git dirty (ascii): git:main*" "git:main*  Fable 5.2"
    rm -f "$REPO/untracked.txt"

    printf 'changed\n' >> "$REPO/a.txt"
    run_sl "$P_REPO"
    has "git dirty: modified tracked file -> main*" "⎇ main*  ★ Fable 5.2"
    git -C "$REPO" checkout -q -- a.txt

    run_sl "$P_REPO" -u NO_COLOR
    has "git colour: branch bright yellow (93)" "${ESC}[93m"
    printf 'new\n' > "$REPO/untracked.txt"
    run_sl "$P_REPO" -u NO_COLOR
    has "git colour: dirty marker red (31)" "${ESC}[31m"
    rm -f "$REPO/untracked.txt"

    printf 'c\n' > "$REPO/c.txt"
    git -C "$REPO" add c.txt && git -C "$REPO" commit -q -m c
    run_sl "$P_REPO"
    has "git ahead: up arrow count" "⎇ main ↑1  ★ Fable 5.2"
    run_sl "$P_REPO" CLAUDE_STATUSLINE_ASCII=1
    has "git ahead (ascii): +1" "git:main +1  Fable 5.2"
    printf 'new\n' > "$REPO/untracked.txt"
    run_sl "$P_REPO"
    has "git dirty + ahead (documented example)" "⎇ main* ↑1  ★ Fable 5.2"
    rm -f "$REPO/untracked.txt"

    if git -C "$REPO" checkout -q -b side origin/main >/dev/null 2>&1 &&
        printf 'b\n' > "$REPO/b.txt" &&
        git -C "$REPO" add b.txt &&
        git -C "$REPO" commit -q -m b &&
        git -C "$REPO" push -q origin side:main >/dev/null 2>&1 &&
        git -C "$REPO" checkout -q main >/dev/null 2>&1; then
        run_sl "$P_REPO"
        has "git ahead and behind" "⎇ main ↑1↓1  ★ Fable 5.2"
        run_sl "$P_REPO" CLAUDE_STATUSLINE_ASCII=1
        has "git ahead and behind (ascii)" "git:main +1-1  Fable 5.2"
    else
        RC=1
        OUT='(git diverge setup failed)'
        fail "git: diverged branch setup"
    fi

    git -C "$REPO" checkout -q --detach main >/dev/null 2>&1
    SHA7=$(git -C "$REPO" rev-parse HEAD | cut -c1-7)
    run_sl "$P_REPO"
    has "git detached HEAD shows (sha7)" "⎇ ($SHA7)  ★ Fable 5.2"
    git -C "$REPO" checkout -q main >/dev/null 2>&1

    run_sl "$P_REPO" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_GIT=0
    lacks "CLAUDE_STATUSLINE_GIT=0: no git: segment" "git:"
    run_sl "$P_REPO" CLAUDE_STATUSLINE_GIT=off
    lacks "CLAUDE_STATUSLINE_GIT=off: no branch segment" "⎇"
    has "CLAUDE_STATUSLINE_GIT=off: rest of the line intact" "📂 repo  ★ Fable 5.2 · xhigh"

    # git not on PATH: call statusline.py directly with an empty PATH.
    mkdir -p "$WORK/emptybin"
    (
        # shellcheck disable=SC2123  # deliberately hide git from the subshell
        PATH="$WORK/emptybin"
        export PATH
        exec "$PY_ABS" "$ROOT/statusline.py" < "$P_REPO"
    ) > "$WORK/out" 2> "$WORK/err"
    RC=$?
    OUT=$(cat "$WORK/out")
    sane "git missing from PATH: exit 0, one line"
    lacks "git missing from PATH: no branch segment" "⎇"
    has "git missing from PATH: rest of the line intact" "📂 repo  ★ Fable 5.2 · xhigh"
else
    for d in "clean repo -> main" "dirty repo -> main*" "ahead/behind" \
        "detached HEAD" "CLAUDE_STATUSLINE_GIT=0" "git missing from PATH"; do
        skip "git: $d" "git not installed"
    done
fi

# ---------------------------------------------------------------- cache
printf '# --- limits cache\n'
fresh_tmp

run_sl "$P_FULL"
sane "cache: first run with limits"
case $(ls -ld "$CACHE_D" 2>&1) in
    drwx------*) pass "cache: dir \$TMPDIR/claude-statusline-\$(id -u) is drwx------" ;;
    *) fail "cache: dir \$TMPDIR/claude-statusline-\$(id -u) is drwx------" "ls -ld: $(ls -ld "$CACHE_D" 2>&1)" ;;
esac
if [ -f "$CF" ]; then
    pass "cache: file is limits-<sha256(config_dir)[:12]>.json"
else
    fail "cache: file is limits-<sha256(config_dir)[:12]>.json" "missing $CF; dir has: $(ls -A "$CACHE_D" 2>&1 | tr '\n' ' ')"
fi
case $(ls -l "$CF" 2>&1) in
    -rw-------*) pass "cache: file is -rw-------" ;;
    *) fail "cache: file is -rw-------" "ls -l: $(ls -l "$CF" 2>&1)" ;;
esac
if python3 - "$CF" > "$WORK/py.out" 2>&1 <<'EOF'
import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    text = f.read()
d = json.loads(text)
assert isinstance(d, dict), "not an object"
assert d.get("version") == 1, "version != 1"
assert set(d) == {"version", "windows"}, "unexpected top-level keys: %r" % sorted(d)
w = d["windows"]
need = {"five_hour", "seven_day", "seven_day_fable", "seven_day_opus"}
assert need <= set(w), "missing windows: %r" % sorted(need - set(w))
allowed = {"used_percentage", "resets_at", "observed_at", "used_usd", "limit_usd", "period"}
for k, v in w.items():
    assert set(v) <= allowed, "window %s has extra keys %r" % (k, sorted(set(v) - allowed))
fh = w["five_hour"]
assert fh["used_percentage"] == 23.4, fh
assert fh["resets_at"] == 1750007500, fh
assert fh["observed_at"] == 1750000000, fh
for bad in ("Fable 5.2", "xhigh", "myproj", "claude-fable", "session", "cost"):
    assert bad not in text, "cache contains %r" % bad
EOF
then
    pass "cache: schema v1, only percentages/timestamps, no other payload data"
else
    fail "cache: schema v1, only percentages/timestamps, no other payload data" "$(cat "$WORK/py.out"; cat "$CF" 2>&1)"
fi

INO1=$(inode "$CF")
run_sl "$P_FULL"
INO2=$(inode "$CF")
if [ -n "$INO1" ] && [ "$INO1" = "$INO2" ]; then
    pass "cache: unchanged payload does not rewrite the file"
else
    fail "cache: unchanged payload does not rewrite the file" "inode before=$INO1 after=$INO2"
fi

run_sl "$P_NOLIM"
sane "cache fallback: exit 0, one line"
has "cache fallback: 5H from cache" "5H: 23%"
has "cache fallback: 5H countdown from cached resets_at" "5H: 23% ↻ 2h 5m"
is_line "cache fallback: line identical to the live one" "$LINE_FULL"

run_sl "$P_NOLIM" CLAUDE_STATUSLINE_MODEL_LIMITS=all
has "cache fallback: per-model filter applies to cached windows" "Opus 7D: 30%"

run_sl "$P_NOLIM" CLAUDE_STATUSLINE_CACHE_TTL=0
has "cache stale (TTL=0): 5H: ~23%" "5H: ~23%"
has "cache stale (TTL=0): countdown kept" "5H: ~23% ↻ 2h 5m"
run_sl "$P_NOLIM" CLAUDE_STATUSLINE_CACHE_TTL=0 -u NO_COLOR
has "cache stale: value dimmed (90)" "${ESC}[90m~23%"

run_sl "$P_NOLIM" CLAUDE_STATUSLINE_CACHE_TTL=abc
has "cache: invalid TTL falls back to 300" "5H: 23% ↻ 2h 5m"
run_sl "$P_NOLIM" CLAUDE_STATUSLINE_NOW=1750000299
has "cache: 299 s old is fresh with TTL 300" "5H: 23% ↻ 2h 0m"
run_sl "$P_NOLIM" CLAUDE_STATUSLINE_NOW=1750000300
has "cache: 300 s old is stale with TTL 300" "5H: ~23% ↻ 2h 0m"

run_sl "$P_NOLIM" CLAUDE_STATUSLINE_NOW=1750010000
has "cache: window past its reset shows --, others stale" "5H: --, 7D: ~61% ↻ 3d 0h"

run_sl "$P_NOLIM" CLAUDE_STATUSLINE_NOW=1750777600
lacks "cache: entries older than 8 days are dropped" "Claude Limits"

# Inodes are compared across a single run: a rewrite goes through a new
# temp file created while the old one still exists, so its inode differs.
INO2=$(inode "$CF")
run_sl "$P_FULL" CLAUDE_STATUSLINE_NOW=1750000200
INO3=$(inode "$CF")
if [ -n "$INO3" ] && [ "$INO3" != "$INO2" ]; then
    pass "cache: refilled by a live reading after the 8-day drop"
else
    fail "cache: refilled by a live reading after the 8-day drop" "inode before=$INO2 after=$INO3"
fi
if python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if d["windows"]["five_hour"]["observed_at"] == 1750000200 else 1)' "$CF" 2> "$WORK/py.out"; then
    pass "cache: refilled entry records the new observed_at"
else
    fail "cache: refilled entry records the new observed_at" "$(cat "$WORK/py.out"; cat "$CF" 2>&1)"
fi

mk <<EOF
{"cwd": "$WORK/myproj", "model": {"id": "claude-fable-5-2", "display_name": "Fable 5.2"},
 "rate_limits": {"five_hour": {"used_percentage": 50, "resets_at": 1750007500}}}
EOF
P_PARTIAL=$P
run_sl "$P_PARTIAL" CLAUDE_STATUSLINE_NOW=1750000200
has "cache: missing windows filled from cache, present ones live" \
    "⏳ Claude Limits - 5H: 50% ↻ 2h 1m, 7D: 61% ↻ 3d 2h, Fable 7D: 12% ↻ 3d 2h"
INO4=$(inode "$CF")
if [ -n "$INO4" ] && [ "$INO4" != "$INO3" ]; then
    pass "cache: changed percentage rewrites the file"
else
    fail "cache: changed percentage rewrites the file" "inode before=$INO3 after=$INO4"
fi

# Age-based refresh with identical values, in its own TMPDIR so that no
# window is new and nothing differs: only the observed_at age can trigger a
# write. TTL 300 -> CACHE_TTL // 2 = 150; "older than" means age > 150.
fresh_tmp
run_sl "$P_FULL" CLAUDE_STATUSLINE_NOW=1750000000
INO5=$(inode "$CF")
run_sl "$P_FULL" CLAUDE_STATUSLINE_NOW=1750000150
INO6=$(inode "$CF")
if [ -n "$INO5" ] && [ "$INO5" = "$INO6" ]; then
    pass "cache: same values, reading 150 s old (not > TTL//2): no rewrite"
else
    fail "cache: same values, reading 150 s old (not > TTL//2): no rewrite" "inode before=$INO5 after=$INO6; cache: $(cat "$CF" 2>&1)"
fi
run_sl "$P_FULL" CLAUDE_STATUSLINE_NOW=1750000151
INO7=$(inode "$CF")
if [ -n "$INO7" ] && [ "$INO7" != "$INO6" ]; then
    pass "cache: same values, reading 151 s old (> TTL//2): rewritten"
else
    fail "cache: same values, reading 151 s old (> TTL//2): rewritten" "inode before=$INO6 after=$INO7"
fi
if python3 - "$CF" > "$WORK/py.out" 2>&1 <<'EOF'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    w = json.load(f)["windows"]
assert w, "no windows cached"
stale = {k: v.get("observed_at") for k, v in w.items() if v.get("observed_at") != 1750000151}
assert not stale, "observed_at not refreshed to 1750000151: %r" % stale
assert w["five_hour"]["used_percentage"] == 23.4, w["five_hour"]
EOF
then
    pass "cache: age-based rewrite refreshes observed_at of every live window"
else
    fail "cache: age-based rewrite refreshes observed_at of every live window" "$(cat "$WORK/py.out"; cat "$CF" 2>&1)"
fi

# loose permissions on an existing cache dir are tightened
fresh_tmp
mkdir -m 755 "$CACHE_D"
run_sl "$P_FULL"
case $(ls -ld "$CACHE_D" 2>&1) in
    drwx------*) pass "cache: existing 0755 dir is tightened to 0700" ;;
    *) fail "cache: existing 0755 dir is tightened to 0700" "ls -ld: $(ls -ld "$CACHE_D" 2>&1)" ;;
esac

# a symlinked cache dir is neither read nor written
fresh_tmp
EVIL="$WORK/evil$TMP_N"
mkdir -m 700 "$EVIL"
cat > "$EVIL/limits-$KEY_DEFAULT.json" <<'EOF'
{"version": 1, "windows": {"five_hour": {"used_percentage": 77, "resets_at": 1750007500, "observed_at": 1750000000}}}
EOF
chmod 600 "$EVIL/limits-$KEY_DEFAULT.json"
cp "$EVIL/limits-$KEY_DEFAULT.json" "$WORK/evil.orig"
ln -s "$EVIL" "$CACHE_D"
run_sl "$P_FULL"
sane "cache dir is a symlink: exit 0, one line"
has "cache dir is a symlink: live limits still shown" "5H: 23% ↻ 2h 5m"
if cmp -s "$EVIL/limits-$KEY_DEFAULT.json" "$WORK/evil.orig" && [ "$(ls -A "$EVIL" | wc -l | tr -d ' ')" = 1 ]; then
    pass "cache dir is a symlink: nothing written through it"
else
    fail "cache dir is a symlink: nothing written through it" "target now has: $(ls -A "$EVIL" | tr '\n' ' ')"
fi
run_sl "$P_NOLIM"
lacks "cache dir is a symlink: nothing read through it" "5H:"

# corrupt / unknown cache files are ignored and replaced
fresh_tmp
mkdir -m 700 "$CACHE_D"
printf 'not json at all' > "$CF"
chmod 600 "$CF"
run_sl "$P_NOLIM"
sane "corrupt cache: exit 0, one line"
lacks "corrupt cache: treated as empty" "5H:"
run_sl "$P_FULL"
if python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if d.get("version") == 1 and "five_hour" in d["windows"] else 1)' "$CF" 2> "$WORK/py.out"; then
    pass "corrupt cache: overwritten with a valid file"
else
    fail "corrupt cache: overwritten with a valid file" "$(cat "$WORK/py.out"; cat "$CF" 2>&1)"
fi

fresh_tmp
mkdir -m 700 "$CACHE_D"
cat > "$CF" <<'EOF'
{"version": 99, "windows": {"five_hour": {"used_percentage": 23.4, "resets_at": 1750007500, "observed_at": 1750000000}}}
EOF
chmod 600 "$CF"
run_sl "$P_NOLIM"
lacks "unknown cache version: treated as empty" "5H:"

# TMPDIR with a trailing slash
fresh_tmp
run_sl "$P_FULL" TMPDIR="$TMPDIR/"
if [ -d "$CACHE_D" ] && [ ! -L "$CACHE_D" ]; then
    pass "cache: TMPDIR with a trailing slash is tolerated"
else
    fail "cache: TMPDIR with a trailing slash is tolerated" "missing $CACHE_D; TMPDIR has: $(ls -A "$TMPDIR" | tr '\n' ' ')"
fi
run_sl "$P_NOLIM"
has "cache: same dir used with and without the trailing slash" "5H: 23%"

# separate profiles do not share a cache
printf '# --- profiles share no cache\n'
fresh_tmp
run_sl "$P_FULL" CLAUDE_CONFIG_DIR="$WORK/A"
has "profile A: live limits" "5H: 23%"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/B"
lacks "profile B: does not see profile A's cached limits" "5H:"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/A"
has "profile A: sees its own cached limits" "5H: 23%"
run_sl "$P_NOLIM"
lacks "default profile: does not see profile A's cached limits" "5H:"

# ---------------------------------------------------------------- profile label
printf '# --- profile label\n'
fresh_tmp
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-work"
has "profile: .claude-work -> work, placed after git and before model" "📂 myproj  ◆ work  ★ Fable 5.2"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-work" CLAUDE_STATUSLINE_ASCII=1
has "profile (ascii): [work]" "myproj  [work]  Fable 5.2 (xhigh)"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-work" -u NO_COLOR
has "profile colour: bright green (92)" "${ESC}[92m"
run_sl "$P_NOLIM" CLAUDE_CODE_CONFIG_DIR="$WORK/claude_personal"
has "profile: CLAUDE_CODE_CONFIG_DIR alias, claude_personal -> personal" "◆ personal  ★"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-work" CLAUDE_CODE_CONFIG_DIR="$WORK/claude_personal"
has "profile: CLAUDE_CONFIG_DIR wins over the alias" "◆ work  ★"
lacks "profile: alias ignored when CLAUDE_CONFIG_DIR is set" "personal"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR= CLAUDE_CODE_CONFIG_DIR="$WORK/claude_personal"
has "profile: empty CLAUDE_CONFIG_DIR falls through to the alias" "◆ personal  ★"
run_sl "$P_NOLIM"
lacks "profile: default config dir -> no label" "◆"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$HOME/.claude"
lacks "profile: explicit ~/.claude -> no label" "◆"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$HOME/.claude/"
lacks "profile: ~/.claude/ with trailing slash -> no label" "◆"
run_sl "$P_NOLIM" 'CLAUDE_CONFIG_DIR=~/.claude'
lacks "profile: literal ~/.claude is expanded -> no label" "◆"
run_sl "$P_NOLIM" 'CLAUDE_CONFIG_DIR=~/.claude-x'
has "profile: literal ~/.claude-x is expanded -> x" "◆ x  ★"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/work/.claude"
has "profile: .../work/.claude -> parent name" "◆ work  ★"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/acme"
has "profile: acme -> acme" "◆ acme  ★"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/Claude.Team"
has "profile: Claude.Team -> Team (prefix is case-insensitive)" "◆ Team  ★"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-abcdefghijklmnopqrstuvwxyz"
has "profile: label truncated to 20 chars" "◆ abcdefghijklmnopqrst  ★"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-work" CLAUDE_STATUSLINE_PROFILE=-
lacks "profile: CLAUDE_STATUSLINE_PROFILE=- hides the label" "◆"
run_sl "$P_NOLIM" CLAUDE_CONFIG_DIR="$WORK/.claude-work" CLAUDE_STATUSLINE_PROFILE=
has "profile: empty CLAUDE_STATUSLINE_PROFILE is ignored" "◆ work  ★"
run_sl "$P_NOLIM" "CLAUDE_STATUSLINE_PROFILE=Team X"
has "profile: CLAUDE_STATUSLINE_PROFILE used verbatim, even for the default dir" "📂 myproj  ◆ Team X  ★ Fable 5.2"
PROF_UTF8=$(printf 'caf\303\251')
run_sl "$P_NOLIM" "CLAUDE_STATUSLINE_PROFILE=$PROF_UTF8" CLAUDE_STATUSLINE_ASCII=1
has "profile (ascii): non-ASCII characters become ?" "[caf?]"
ascii_printable "profile (ascii): pure printable ASCII"

# ---------------------------------------------------------------- spend
printf '# --- spend limit\n'
fresh_tmp
fx spend.json "$WORK/myproj"
P_SPEND=$P
run_sl "$P_SPEND"
sane "spend: exit 0, one line"
has "spend: pct and dollars" "Spend: 63% (\$314/\$500)"
is_line "spend: whole line" "📂 myproj  ★ Fable 5.2  |  ⏳ Claude Limits - Spend: 63% (\$314/\$500) ↻ 23d 3h"
run_sl "$P_SPEND" CLAUDE_STATUSLINE_ASCII=1
is_line "spend (ascii): whole line" "myproj  Fable 5.2  |  limits Spend: 63% (\$314/\$500) (23d 3h)"
run_sl "$P_NOLIM"
has "spend: cached with its dollar amounts" "Spend: 63% (\$314/\$500) ↻ 23d 3h"

# ---------------------------------------------------------------- account
printf '# --- account\n'
# A fake Claude Code config file: the identity block, a planted fake secret,
# and a decoy "oauthAccount" mentioned inside an unrelated string value.
AH="$WORK/acct-home"
mkdir -p "$AH" "$WORK/acct-prof/.claude-work" "$WORK/acct-empty"
cat > "$AH/.claude.json" <<'JSON'
{"numStartups": 7,
 "primaryApiKey": "SENTINEL-FAKE-SECRET-123",
 "projects": {"/p": {"lastPrompt": "see \"oauthAccount\": {\"emailAddress\": \"decoy@evil.test\"}"}},
 "oauthAccount": {"accountUuid": "00000000-0000-0000-0000-000000000000",
                  "emailAddress": "jane.doe@example.com",
                  "organizationName": "Example Org",
                  "displayName": "Jane"}}
JSON
printf '{"oauthAccount": {"emailAddress": "w.person@corp.example", "organizationName": "Corp"}}\n' \
    > "$WORK/acct-prof/.claude-work/.claude.json"
fresh_tmp
run_sl "$P_NOLIM" -C "$WORK/myproj" HOME="$AH"
sane "account: exit 0, one line"
has "account: default mode shows the email's user part after the folder" "📂 myproj  👤 jane.doe  ★ Fable 5.2"
lacks "account: default mode hides the domain" "example.com"
lacks "account: decoy inside a string value is ignored" "decoy"
lacks "account: planted secret never shown" "SENTINEL"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_STATUSLINE_ACCOUNT=email
has "account: email mode" "👤 jane.doe@example.com  ★"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_STATUSLINE_ACCOUNT=org
has "account: org mode" "👤 Example Org  ★"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_STATUSLINE_ACCOUNT=off
lacks "account: off hides it" "👤"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_STATUSLINE_ACCOUNT=0
lacks "account: falsy hides it" "👤"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_STATUSLINE_ACCOUNT=bogus
has "account: unknown mode falls back to user" "👤 jane.doe  ★"
run_sl "$P_NOLIM" -C "$WORK/myproj" HOME="$AH" CLAUDE_STATUSLINE_ASCII=1
has "account (ascii): acct:<user>" "myproj  acct:jane.doe  Fable 5.2 (xhigh)"
ascii_printable "account (ascii): pure printable ASCII"
run_sl "$P_NOLIM" HOME="$AH" -u NO_COLOR
has "account colour: white (37)" "${ESC}[37m"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_CONFIG_DIR="$WORK/acct-prof/.claude-work"
has "account: CLAUDE_CONFIG_DIR reads <dir>/.claude.json, after the profile" "◆ work  👤 w.person  ★"
lacks "account: CLAUDE_CONFIG_DIR ignores ~/.claude.json" "jane"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_CODE_CONFIG_DIR="$WORK/acct-prof/.claude-work"
has "account: CLAUDE_CODE_CONFIG_DIR alias" "👤 w.person  ★"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_CONFIG_DIR="$WORK/acct-empty"
lacks "account: config dir without .claude.json -> no account" "👤"
stderr_empty "account: missing file is silent"
printf '{"oauthAccount": null}\n' > "$WORK/acct-empty/.claude.json"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_CONFIG_DIR="$WORK/acct-empty"
lacks "account: null oauthAccount (API key login) -> no account" "👤"
printf 'not json {"oauthAccount": \n' > "$WORK/acct-empty/.claude.json"
run_sl "$P_NOLIM" HOME="$AH" CLAUDE_CONFIG_DIR="$WORK/acct-empty"
sane "account: corrupt config file -> still one line"
lacks "account: corrupt config file -> no account" "👤"
if grep -r SENTINEL "$TMPDIR" >/dev/null 2>&1; then
    fail "account: nothing from the config file reaches the cache"
else
    pass "account: nothing from the config file reaches the cache"
fi

# ---------------------------------------------------------------- width
printf '# --- width (COLUMNS)\n'
fresh_tmp
fx full.json "$WORK/w"
P_W=$P
W0='w  [work]  Fable 5.2 (xhigh)  |  ctx [####------] 43%  |  limits 5H: 23% (2h 5m), 7D: 61% (3d 3h), Fable 7D: 12% (3d 3h)'
W1='w  [work]  Fable 5.2 (xhigh)  |  ctx [####------] 43%  |  limits 5H: 23%, 7D: 61%, Fable 7D: 12%'
W2='w  [work]  Fable 5.2 (xhigh)  |  ctx [####------] 43%  |  limits 5H: 23%, 7D: 61%'
W3='w  [work]  Fable 5.2 (xhigh)  |  ctx 43%  |  limits 5H: 23%, 7D: 61%'
W4='w  Fable 5.2 (xhigh)  |  ctx 43%  |  limits 5H: 23%, 7D: 61%'
W5='w  Fable 5.2  |  ctx 43%  |  limits 5H: 23%, 7D: 61%'

run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work
is_line "width: COLUMNS unset -> full line" "$W0"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=124
is_line "width: fits COLUMNS-4 exactly -> unchanged" "$W0"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=123
is_line "width: one over -> step 1 (drop countdowns)" "$W1"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=100
is_line "width: step 1 stops once it fits" "$W1"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=85
is_line "width: step 2 (drop per-model and Spend windows)" "$W2"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=72
is_line "width: step 3 (context without bar)" "$W3"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=64
is_line "width: step 4 (drop profile)" "$W4"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=56
is_line "width: step 5 (drop effort)" "$W5"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work COLUMNS=10
is_line "width: steps run out -> most compact line still printed" "$W5"
run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 COLUMNS=60
sane "width: narrow COLUMNS=60: exit 0, one line"
max_len "width: narrow COLUMNS=60 (ascii) -> line <= 56 chars" 56
for cols in 0 -5 abc; do
    run_sl "$P_W" CLAUDE_STATUSLINE_ASCII=1 CLAUDE_STATUSLINE_PROFILE=work "COLUMNS=$cols"
    is_line "width: COLUMNS=$cols is ignored" "$W0"
done

U0='📂 w  ★ Fable 5.2 · xhigh  |  🧠 Context [████░░░░░░] 43%  |  ⏳ Claude Limits - 5H: 23% ↻ 2h 5m, 7D: 61% ↻ 3d 3h, Fable 7D: 12% ↻ 3d 3h'
U1='📂 w  ★ Fable 5.2 · xhigh  |  🧠 Context [████░░░░░░] 43%  |  ⏳ Claude Limits - 5H: 23%, 7D: 61%, Fable 7D: 12%'
run_sl "$P_W" COLUMNS=140
is_line "width (unicode): emoji count as 2 columns, 136 fits COLUMNS=140" "$U0"
run_sl "$P_W" COLUMNS=139
is_line "width (unicode): 136 > 135 -> drop countdowns" "$U1"

# ---------------------------------------------------------------- launcher
printf '# --- launcher\n'
fresh_tmp
run_sl "$P_FULL" -C "$WORK/myproj" CLAUDE_STATUSLINE_PYTHON=/nonexistent/python3
sane "launcher fallback: exit 0, one line"
has "launcher fallback: python3 not found" "python3 not found"
is_line "launcher fallback: folder + notice" "myproj  (claude-statusline: python3 not found)"
ascii_printable "launcher fallback: pure printable ASCII"

run_sl "$P_FULL" CLAUDE_STATUSLINE_PYTHON="$PY_ABS"
is_line "launcher: CLAUDE_STATUSLINE_PYTHON is used" "$LINE_FULL"

(
    cd "$ROOT" || exit 97
    exec sh ./statusline.sh < "$P_FULL"
) > "$WORK/out" 2> "$WORK/err"
RC=$?
OUT=$(cat "$WORK/out")
is_line "launcher: works when invoked by a relative path" "$LINE_FULL"

# ---------------------------------------------------------------- summary
printf '1..%d\n' "$T_NUM"
if [ "$T_FAIL" -eq 0 ]; then
    printf '# smoke-test: all %d checks passed (%d skipped)\n' "$T_NUM" "$T_SKIP"
    exit 0
fi
printf '# smoke-test: %d of %d checks FAILED (%d skipped)\n' "$T_FAIL" "$T_NUM" "$T_SKIP"
exit 1
