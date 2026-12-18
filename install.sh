#!/bin/sh
# install.sh - install or remove claude-statusline for Claude Code.
#
# Usage: sh install.sh [--uninstall] [--config-dir DIR] [--dry-run] [-h|--help]
#
#   (no option)       copy statusline.py and statusline.sh to DIR/claude-statusline/
#                     and point the statusLine entry of DIR/settings.json at them
#   --uninstall       restore the previous statusLine (or remove ours), delete the
#                     copies and this user's cached limits readings
#   --config-dir DIR  Claude Code config dir; default $CLAUDE_CONFIG_DIR, then
#                     $CLAUDE_CODE_CONFIG_DIR, then ~/.claude
#   --dry-run         print what would be done and change nothing
#   -h, --help        show this help
#
# Needs python3 >= 3.8 ($CLAUDE_STATUSLINE_PYTHON overrides the interpreter).
# Safe to re-run: settings.json is only rewritten when it changes, and it is
# backed up first. Only settings.json and DIR/claude-statusline/ are touched.

usage() {
    cat <<'EOF'
Usage: sh install.sh [--uninstall] [--config-dir DIR] [--dry-run] [-h|--help]

Install claude-statusline into a Claude Code config dir, or remove it.

  (no option)       copy statusline.py and statusline.sh to DIR/claude-statusline/
                    and set "statusLine" in DIR/settings.json (any previous
                    statusLine is saved and restored by --uninstall)
  --uninstall       restore the previous statusLine (or remove ours), delete the
                    installed copies and this user's cached limits readings
  --config-dir DIR  Claude Code config dir (default: $CLAUDE_CONFIG_DIR, then
                    $CLAUDE_CODE_CONFIG_DIR, then ~/.claude)
  --dry-run         print what would be done, change nothing
  -h, --help        show this help

settings.json is backed up before every change. Needs python3 >= 3.8
($CLAUDE_STATUSLINE_PYTHON selects another interpreter).
EOF
}

die() {
    printf 'claude-statusline: error: %s\n' "$*" >&2
    exit 1
}

mode=install
dry_run=0
config_arg=
config_set=0
while [ $# -gt 0 ]; do
    case $1 in
        --uninstall)
            mode=uninstall
            ;;
        --dry-run)
            dry_run=1
            ;;
        --config-dir)
            [ $# -ge 2 ] || die "--config-dir needs a directory (see --help)"
            config_arg=$2
            config_set=1
            shift
            ;;
        --config-dir=*)
            config_arg=${1#--config-dir=}
            config_set=1
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            printf 'claude-statusline: error: unknown option: %s\n' "$1" >&2
            usage >&2
            exit 1
            ;;
    esac
    shift
done

if [ "$config_set" = 1 ]; then
    [ -n "$config_arg" ] || die "--config-dir needs a non-empty directory"
    config_dir=$config_arg
elif [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    config_dir=$CLAUDE_CONFIG_DIR
elif [ -n "${CLAUDE_CODE_CONFIG_DIR:-}" ]; then
    config_dir=$CLAUDE_CODE_CONFIG_DIR
elif [ -n "${HOME:-}" ]; then
    config_dir=$HOME/.claude
else
    die "HOME is not set; pass --config-dir DIR"
fi

src_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P) ||
    die "cannot locate the directory containing install.sh"
if [ "$mode" = install ]; then
    for name in statusline.py statusline.sh; do
        [ -f "$src_dir/$name" ] ||
            die "missing $src_dir/$name; run install.sh from a complete checkout"
    done
fi

# Same interpreter choice as statusline.sh, plus a version check.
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
if [ "$py" = /usr/bin/python3 ] && [ "$(uname -s 2>/dev/null)" = Darwin ] &&
    ! xcode-select -p >/dev/null 2>&1; then
    die "/usr/bin/python3 needs the Xcode Command Line Tools: run 'xcode-select --install', or install Python 3 from Homebrew or python.org"
fi
[ -n "$py" ] || die "python3 not found; install Python 3.8 or newer"
"$py" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1 ||
    die "$py is older than Python 3.8; install Python 3.8 or newer"

stamp=$(date +%Y%m%d%H%M%S)

# All JSON and file work happens in Python; every value arrives through argv.
"$py" -I - "$mode" "$dry_run" "$config_dir" "$src_dir" "$stamp" "${TMPDIR:-/tmp}" <<'PY'
import copy
import fnmatch
import json
import os
import shlex
import stat
import sys
import tempfile
import time

PREFIX = "claude-statusline: "
MARK = "claude-statusline/statusline.sh"
SCRIPTS = ("statusline.py", "statusline.sh")


class Fail(Exception):
    pass


def say(msg):
    sys.stdout.write(PREFIX + msg + "\n")


def is_ours(value):
    return (
        isinstance(value, dict)
        and isinstance(value.get("command"), str)
        and MARK in value["command"]
    )


def dumps(obj):
    try:
        text = json.dumps(obj, indent=2, ensure_ascii=False) + "\n"
        return text.encode("utf-8")
    except UnicodeEncodeError:
        return (json.dumps(obj, indent=2) + "\n").encode("ascii")


def load_json(path, empty_ok):
    """Return (exists, value, raw_bytes, mode); raise Fail if unreadable or not JSON."""
    try:
        with open(path, "rb") as f:
            mode = stat.S_IMODE(os.fstat(f.fileno()).st_mode)
            raw = f.read()
    except FileNotFoundError:
        return False, None, None, None
    except OSError as e:
        raise Fail("cannot read %s: %s" % (path, e.strerror or e)) from None
    try:
        text = raw.decode("utf-8-sig")
        if empty_ok and not text.strip():
            value = {}
        else:
            value = json.loads(text)
    except ValueError as e:
        raise Fail("%s is not valid JSON (%s); fix or move it, then re-run" % (path, e)) from None
    return True, value, raw, mode


def write_atomic(path, data, mode, follow):
    """Write via a temp file in the same dir + os.replace; follow=True keeps a symlinked path a symlink."""
    target = os.path.realpath(path) if follow else path
    fd, tmp = tempfile.mkstemp(
        dir=os.path.dirname(target) or ".", prefix="." + os.path.basename(target) + "."
    )
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
            os.fchmod(f.fileno(), mode)
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def backup_candidates(settings, stamp):
    base = settings + ".bak-claude-statusline-" + stamp
    yield base
    n = 1
    while True:
        yield "%s-%d" % (base, n)
        n += 1


def next_backup(settings, stamp):
    for name in backup_candidates(settings, stamp):
        if not os.path.lexists(name):
            return name


def make_backup(settings, stamp, raw, mode):
    for name in backup_candidates(settings, stamp):
        try:
            fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            continue
        with os.fdopen(fd, "wb") as f:
            f.write(raw)
            f.flush()
            os.fchmod(f.fileno(), mode)
        return name


def same_dir(a, b):
    try:
        return os.path.samefile(a, b)
    except OSError:
        return False


def script_current(src, dst):
    try:
        st = os.lstat(dst)
        if not stat.S_ISREG(st.st_mode) or stat.S_IMODE(st.st_mode) != 0o755:
            return False
        with open(src, "rb") as a, open(dst, "rb") as b:
            return a.read() == b.read()
    except OSError:
        return False


def cache_files(tmp_root):
    """This uid's cache dir, its limits-*.json files, and whether it holds nothing else.

    Returns (None, [], False) unless the dir is our own real (non-symlink) dir.
    """
    cdir = os.path.join(tmp_root or "/tmp", "claude-statusline-%d" % os.getuid())
    try:
        st = os.lstat(cdir)
    except OSError:
        return None, [], False
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        return None, [], False
    try:
        entries = os.listdir(cdir)
    except OSError:
        return None, [], False
    names = sorted(n for n in entries if fnmatch.fnmatchcase(n, "limits-*.json"))
    return cdir, [os.path.join(cdir, n) for n in names], len(names) == len(entries)


def install(cfg, src_dir, dry, stamp):
    dest = os.path.join(cfg, "claude-statusline")
    settings = os.path.join(cfg, "settings.json")
    prev_path = os.path.join(dest, "previous-statusline.json")
    command = "sh " + shlex.quote(os.path.join(dest, "statusline.sh"))

    exists, data, raw, mode = load_json(settings, empty_ok=True)
    if exists and not isinstance(data, dict):
        raise Fail("%s does not hold a JSON object; fix or move it, then re-run" % settings)
    old = data if exists else {}
    new = copy.deepcopy(old)
    if "statusLine" in new and is_ours(new["statusLine"]):
        kind = "ours"
        new["statusLine"]["type"] = "command"
        new["statusLine"]["command"] = command
    else:
        kind = "foreign" if "statusLine" in new else "absent"
        new["statusLine"] = {"type": "command", "command": command, "padding": 0}
    changed = not exists or dumps(new) != dumps(old)
    save_prev = kind == "foreign" and not os.path.lexists(prev_path)
    in_place = same_dir(src_dir, dest)
    file_mode = mode if exists else 0o644

    if dry:
        say("dry run: nothing will be changed")
        if in_place:
            say("would leave the scripts in %s (it is the source directory)" % dest)
        else:
            say("would copy statusline.py and statusline.sh to %s (mode 755)" % dest)
        if changed and exists:
            say("would back up %s to %s" % (settings, next_backup(settings, stamp)))
        if save_prev:
            say("would save the current statusLine to %s" % prev_path)
        elif kind == "foreign":
            say("would keep the statusLine already saved in %s" % prev_path)
        if not exists:
            say("would create %s with statusLine: %s" % (settings, command))
        elif changed:
            verb = {"absent": "add", "ours": "update", "foreign": "replace"}[kind]
            say("would %s statusLine in %s: %s" % (verb, settings, command))
        else:
            say("%s already uses claude-statusline; it would stay unchanged" % settings)
        return 0

    os.makedirs(dest, exist_ok=True)
    if in_place:
        say("scripts already in place in %s" % dest)
    else:
        copied = 0
        for name in SCRIPTS:
            src = os.path.join(src_dir, name)
            dst = os.path.join(dest, name)
            if not script_current(src, dst):
                with open(src, "rb") as f:
                    write_atomic(dst, f.read(), 0o755, follow=False)
                copied += 1
        if copied:
            say("installed statusline.py and statusline.sh in %s" % dest)
        else:
            say("statusline.py and statusline.sh in %s are up to date" % dest)

    if changed:
        if exists:
            say("backed up %s to %s" % (settings, make_backup(settings, stamp, raw, mode)))
        if kind == "foreign":
            if save_prev:
                write_atomic(prev_path, dumps(old["statusLine"]), file_mode, follow=False)
                say("note: replaced the existing statusLine; it is saved in %s and"
                    " 'sh install.sh --uninstall' restores it" % prev_path)
            else:
                say("note: replaced the existing statusLine; kept the earlier one saved in %s"
                    " (the replaced value is in the backup)" % prev_path)
        write_atomic(settings, dumps(new), file_mode, follow=True)
        if exists:
            say("set statusLine in %s: %s" % (settings, command))
        else:
            say("created %s with statusLine: %s" % (settings, command))
    else:
        say("%s already uses claude-statusline; left it unchanged" % settings)
    say("Restart Claude Code to load it.")
    return 0


def uninstall(cfg, src_dir, dry, stamp, tmp_root):
    dest = os.path.join(cfg, "claude-statusline")
    settings = os.path.join(cfg, "settings.json")
    prev_path = os.path.join(dest, "previous-statusline.json")

    exists, data, raw, mode = load_json(settings, empty_ok=True)
    if exists and not isinstance(data, dict):
        raise Fail("%s does not hold a JSON object; fix or move it, then re-run" % settings)
    action = None
    new = None
    if exists and "statusLine" in data:
        if is_ours(data["statusLine"]):
            new = copy.deepcopy(data)
            p_exists, p_value, _, _ = load_json(prev_path, empty_ok=False)
            if p_exists:
                action = "restore"
                new["statusLine"] = p_value
            else:
                action = "remove"
                del new["statusLine"]
        else:
            action = "foreign"

    # Never delete through a symlinked DEST or out of the checkout being run.
    keep_scripts = os.path.islink(dest) or same_dir(src_dir, dest)
    names = ("previous-statusline.json",) if keep_scripts else SCRIPTS + ("previous-statusline.json",)
    files = [os.path.join(dest, n) for n in names if os.path.lexists(os.path.join(dest, n))]
    cdir, cached, cdir_clears = cache_files(tmp_root)
    dest_is_dir = os.path.isdir(dest) and not os.path.islink(dest)

    if action == "foreign":
        say("note: the statusLine in %s is not claude-statusline's; leaving it as it is" % settings)
    if action not in ("restore", "remove") and not files and not cached and not cdir_clears and not (
        dest_is_dir and not keep_scripts and not os.listdir(dest)
    ):
        say("nothing to uninstall in %s" % cfg)
        return 0

    if dry:
        say("dry run: nothing will be changed")
        if action:
            if action != "foreign":
                say("would back up %s to %s" % (settings, next_backup(settings, stamp)))
            if action == "restore":
                say("would restore the previous statusLine from %s" % prev_path)
            elif action == "remove":
                say("would remove statusLine from %s" % settings)
        for p in files:
            say("would remove %s" % p)
        if dest_is_dir and not keep_scripts:
            say("would remove %s if it is then empty" % dest)
        if cached:
            say("would remove %d cached limits file(s) in %s" % (len(cached), cdir))
        if cdir_clears:
            say("would remove the cache dir %s" % cdir)
        return 0

    if action in ("restore", "remove"):
        say("backed up %s to %s" % (settings, make_backup(settings, stamp, raw, mode)))
        write_atomic(settings, dumps(new), mode, follow=True)
        if action == "restore":
            say("restored the previous statusLine in %s" % settings)
        else:
            say("removed statusLine from %s" % settings)
    if keep_scripts:
        say("left the scripts in %s (a symlink or the source directory)" % dest)
    removed = []
    for p in files:
        if stat.S_ISDIR(os.lstat(p).st_mode):
            say("skipped %s (a directory)" % p)
            continue
        os.unlink(p)
        removed.append(os.path.basename(p))
    if removed:
        say("removed %s from %s" % (", ".join(removed), dest))
    if dest_is_dir and not keep_scripts:
        try:
            os.rmdir(dest)
            say("removed %s" % dest)
        except OSError:
            say("left %s (it holds other files)" % dest)
    for p in cached:
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    if cached:
        say("removed cached limits readings from %s" % cdir)
    if cdir is not None:
        try:
            os.rmdir(cdir)
            say("removed the cache dir %s" % cdir)
        except OSError:
            if cached:
                say("left the cache dir %s (it holds other files)" % cdir)
    if action in ("restore", "remove"):
        say("Restart Claude Code to apply the change.")
    return 0


def main(argv):
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="backslashreplace")
        except Exception:
            pass
    op, dry, raw_cfg, src_dir, stamp, tmp_root = argv[1:7]
    if not (len(stamp) == 14 and stamp.isdigit()):
        stamp = time.strftime("%Y%m%d%H%M%S")
    cfg = os.path.abspath(os.path.expanduser(raw_cfg))
    try:
        if op == "install":
            return install(cfg, src_dir, dry == "1", stamp)
        return uninstall(cfg, src_dir, dry == "1", stamp, tmp_root)
    except Fail as e:
        sys.stderr.write(PREFIX + "error: %s\n" % e)
    except OSError as e:
        sys.stderr.write(PREFIX + "error: %s\n" % e)
    return 1


sys.exit(main(sys.argv))
PY
