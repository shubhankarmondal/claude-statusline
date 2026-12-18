#!/usr/bin/env python3
"""claude-statusline: a one-line status bar for Claude Code.

Claude Code runs the configured status line command whenever the session
updates and writes a JSON payload to its stdin. This script reads that
payload and prints one line:

    folder  git branch  profile  account  model + effort  |  context  |  limits

Everything comes from four places: the stdin payload (cwd, model, effort,
context_window, rate_limits), `git status` in the payload's working directory,
the "oauthAccount" block of Claude Code's own config file (the signed-in
account's email and organisation; the rest of that file is never decoded), and
a small per-user cache of the last rate-limit readings, so the limits readout
stays visible while a payload arrives without them. The cache lives in
${TMPDIR:-/tmp}/claude-statusline-<uid>/ and holds only percentages, reset
times and spend figures. Credentials (.credentials.json, the macOS Keychain)
are never opened and nothing touches the network.

Environment (truthy: 1/true/yes/on, falsy: 0/false/no/off):
  CLAUDE_STATUSLINE_ASCII         truthy: pure 7-bit ASCII output, no icons
  NO_COLOR                        any non-empty value: no ANSI colours
  CLAUDE_STATUSLINE_NO_COLOR      truthy: same as NO_COLOR
  CLAUDE_STATUSLINE_CACHE_TTL     seconds a cached reading stays fresh (300)
  CLAUDE_STATUSLINE_MODEL_LIMITS  per-model weekly windows: current|all|off
  CLAUDE_STATUSLINE_PROFILE       profile label override; "-" hides it
  CLAUDE_STATUSLINE_ACCOUNT       signed-in account: user|email|org|off (user)
  CLAUDE_STATUSLINE_GIT           falsy: no git calls, no git segment
  CLAUDE_STATUSLINE_DEBUG         truthy: write errors to stderr
  CLAUDE_STATUSLINE_NOW           epoch seconds used as "now" (testing)
  CLAUDE_CONFIG_DIR               Claude Code config dir: profile, account, cache
  CLAUDE_CODE_CONFIG_DIR          alias, used when CLAUDE_CONFIG_DIR is unset
  COLUMNS                         terminal width; segments shrink to fit

The script always prints exactly one line and exits 0, whatever the input.
"""

# Keep this file parseable by Python 3.6 so old interpreters reach the
# version check in main() instead of failing with a syntax error.

import hashlib
import json
import math
import os
import re
import shutil
import stat
import subprocess
import sys
import time
import unicodedata
from collections import namedtuple

VERSION = "1.0.0"

TRUTHY = ("1", "true", "yes", "on")
FALSY = ("0", "false", "no", "off")

DEFAULT_CACHE_TTL = 300
CACHE_MAX_AGE = 8 * 86400
CACHE_VERSION = 1

GIT_TIMEOUT = 1.0
GIT_FALLBACK_TIMEOUT = 0.5
XCODE_SELECT_TIMEOUT = 0.5

# On macOS without the Command Line Tools this is a stub that opens the
# "install developer tools" dialog every time it runs.
MACOS_GIT_STUB = "/usr/bin/git"

RESET = "\033[0m"
RED = "\033[31m"
GREEN = "\033[32m"
YELLOW = "\033[33m"
MAGENTA = "\033[35m"
WHITE = "\033[37m"
CYAN = "\033[36m"
GREY = "\033[90m"
BRIGHT_GREEN = "\033[92m"
BRIGHT_YELLOW = "\033[93m"
BRIGHT_BLUE = "\033[94m"

# Window states: live from the payload or a recent cache entry, an older
# cache entry, or a cached window whose reset time has already passed.
FRESH = "fresh"
STALE = "stale"
EXPIRED = "expired"

FIXED_WINDOWS = ("five_hour", "seven_day")
SPEND_WINDOW = "spend_limit"
MODEL_WINDOW_PREFIX = "seven_day_"
MODEL_WINDOW_RE = re.compile(r"\Aseven_day_[a-z0-9_]+\Z")
FAMILY_RE = re.compile(r"fable|opus|sonnet|haiku")
CLAUDE_TOKEN_RE = re.compile(r"claude-([a-z0-9_]+)")
CLAUDE_PREFIX_RE = re.compile(r"claude[-_.]?", re.IGNORECASE)
ANSI_RE = re.compile(r"\033\[[0-9;]*m")
ACCOUNT_KEY = '"oauthAccount"'
ACCOUNT_COLON_RE = re.compile(r"\s*:\s*")
ACCOUNT_MAX_BYTES = 64 * 1024 * 1024
ACCOUNT_MODES = ("user", "email", "org", "off")

# Steps taken, in order, while the line is wider than the terminal allows.
DEGRADE_STEPS = (
    "countdowns", "extra_windows", "context_bar", "profile", "account", "effort",
)

GitInfo = namedtuple("GitInfo", "branch dirty ahead behind")


# ---------------------------------------------------------------- helpers


def debug_enabled():
    return env_flag(os.environ, "CLAUDE_STATUSLINE_DEBUG", False)


def report_error():
    """Print the current exception to stderr when debugging is on."""
    if debug_enabled():
        import traceback

        sys.stderr.write("claude-statusline: error\n")
        traceback.print_exc(file=sys.stderr)


def attempt(default, func, *args):
    """Run func(*args); on any error report it and return default."""
    try:
        return func(*args)
    except Exception:
        report_error()
        return default


def env_flag(environ, name, default):
    value = environ.get(name)
    if value is None:
        return default
    value = value.strip().lower()
    if value in TRUTHY:
        return True
    if value in FALSY:
        return False
    return default


def env_int(environ, name):
    """The variable as an int, or None when unset or not an integer."""
    value = environ.get(name)
    if value is None:
        return None
    try:
        return int(value.strip())
    except ValueError:
        return None


def is_num(value):
    """True for a finite JSON number (bools are not numbers here)."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        return False


def round_half_up(value):
    return int(math.floor(value + 0.5))


def countdown(seconds):
    """Compact time until reset: "3d 3h", "2h 5m" or "0m"."""
    secs = max(0, int(seconds))
    days, rem = divmod(secs, 86400)
    hours, rem = divmod(rem, 3600)
    minutes = rem // 60
    if days > 0:
        return "%dd %dh" % (days, hours)
    if hours > 0:
        return "%dh %dm" % (hours, minutes)
    return "%dm" % minutes


def clean_text(text, ascii_mode):
    """Make payload or filesystem text safe for a single terminal line.

    Control, format (e.g. bidi overrides) and surrogate characters become
    "?", and so does anything outside printable ASCII in ASCII mode.
    """
    out = []
    for ch in text:
        category = unicodedata.category(ch)
        if category in ("Cc", "Cs", "Zl", "Zp") or (
            category == "Cf" and ch not in "\u200c\u200d"
        ):
            out.append("?")
        elif ascii_mode and ord(ch) > 126:
            out.append("?")
        else:
            out.append(ch)
    return "".join(out)


def char_width(ch):
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    if unicodedata.east_asian_width(ch) in ("W", "F"):
        return 2
    if 0x1F000 <= ord(ch) <= 0x1FAFF:
        return 2
    return 1


def visible_width(line):
    """Terminal cells the line occupies, ignoring colour escapes."""
    return sum(char_width(ch) for ch in ANSI_RE.sub("", line))


def get_dict(obj, key):
    value = obj.get(key) if isinstance(obj, dict) else None
    return value if isinstance(value, dict) else {}


def get_str(obj, key):
    value = obj.get(key) if isinstance(obj, dict) else None
    return value if isinstance(value, str) and value else None


# --------------------------------------------------------------- settings


def resolve_config_dir(environ):
    """Claude Code's config dir, and whether it is the default ~/.claude."""
    default = os.path.expanduser("~/.claude")
    raw = environ.get("CLAUDE_CONFIG_DIR") or environ.get("CLAUDE_CODE_CONFIG_DIR")
    if raw:
        path = os.path.expanduser(raw)
        try:
            path = os.path.abspath(path)
        except OSError:
            path = os.path.normpath(path)
    else:
        path = default
    return path, os.path.normpath(path) == os.path.normpath(default)


def parse_account_mode(value):
    value = (value or "").strip().lower()
    if value in FALSY:
        return "off"
    return value if value in ACCOUNT_MODES else "user"


def parse_model_limits(value):
    value = (value or "").strip().lower()
    if value == "all":
        return "all"
    if value == "off" or value in FALSY:
        return "off"
    return "current"


class Settings(object):
    """Everything the environment decides, read once."""

    def __init__(self, environ):
        self.ascii = env_flag(environ, "CLAUDE_STATUSLINE_ASCII", False)
        self.color = not (
            environ.get("NO_COLOR")
            or env_flag(environ, "CLAUDE_STATUSLINE_NO_COLOR", False)
        )
        ttl = env_int(environ, "CLAUDE_STATUSLINE_CACHE_TTL")
        self.cache_ttl = ttl if ttl is not None and ttl >= 0 else DEFAULT_CACHE_TTL
        self.model_limits = parse_model_limits(
            environ.get("CLAUDE_STATUSLINE_MODEL_LIMITS")
        )
        self.profile_override = (environ.get("CLAUDE_STATUSLINE_PROFILE") or "").strip()
        self.git = env_flag(environ, "CLAUDE_STATUSLINE_GIT", True)
        now = env_int(environ, "CLAUDE_STATUSLINE_NOW")
        self.now = now if now is not None else int(time.time())
        columns = env_int(environ, "COLUMNS")
        self.columns = columns if columns is not None and columns > 0 else None
        self.tmpdir = environ.get("TMPDIR") or "/tmp"
        self.config_dir, self.is_default_dir = resolve_config_dir(environ)
        self.config_dir_from_env = bool(
            environ.get("CLAUDE_CONFIG_DIR") or environ.get("CLAUDE_CODE_CONFIG_DIR")
        )
        self.account_mode = parse_account_mode(environ.get("CLAUDE_STATUSLINE_ACCOUNT"))


# ---------------------------------------------------------------- payload


def read_payload():
    """The stdin JSON object, or {} when stdin is empty or not an object."""
    try:
        raw = sys.stdin.buffer.read()
        data = json.loads(raw.decode("utf-8-sig", "replace"))
    except Exception:
        return {}
    return data if isinstance(data, dict) else {}


def payload_cwd(payload):
    cwd = get_str(get_dict(payload, "workspace"), "current_dir") or get_str(
        payload, "cwd"
    )
    if cwd:
        return cwd
    try:
        return os.getcwd()
    except OSError:
        return os.environ.get("PWD") or "."


def dir_label(cwd):
    """Basename of cwd; "/" for the root and "~" for the home dir itself."""
    path = os.path.normpath(cwd)
    if path in ("/", "//"):
        return "/"
    if path == os.path.normpath(os.path.expanduser("~")):
        return "~"
    return os.path.basename(path) or path


def model_info(payload):
    """(display name, family) of the active model; either may be None."""
    model = payload.get("model")
    if isinstance(model, str):
        model = {"display_name": model}
    model_id = get_str(model, "id") or ""
    display = get_str(model, "display_name") or ""
    found = FAMILY_RE.search((model_id + " " + display).lower())
    if found:
        family = found.group(0)
    else:
        token = CLAUDE_TOKEN_RE.search(model_id.lower())
        family = token.group(1) if token else None
    return (display or model_id or None), family


def effort_level(payload):
    effort = payload.get("effort")
    if isinstance(effort, str):
        return effort or None
    return get_str(effort, "level")


def context_percent(payload):
    """Percent of the context window in use, or None when unknown."""
    window = get_dict(payload, "context_window")
    used = window.get("used_percentage")
    if is_num(used):
        return float(used)
    usage = window.get("current_usage")
    size = window.get("context_window_size")
    if isinstance(usage, dict) and is_num(size) and size > 0:
        keys = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
        tokens = sum(usage[k] for k in keys if is_num(usage.get(k)))
        return tokens / float(size) * 100.0
    return None


def profile_label(settings):
    """Label for a non-default config dir, e.g. ~/.claude-work -> "work"."""
    override = settings.profile_override
    if override:
        return None if override == "-" else override
    if settings.is_default_dir:
        return None
    path = os.path.normpath(settings.config_dir)
    label = os.path.basename(path).lstrip(".")
    prefix = CLAUDE_PREFIX_RE.match(label)
    if prefix:
        label = label[prefix.end():]
    if not label:
        label = os.path.basename(os.path.dirname(path))
    return (label or "custom")[:20]


# ---------------------------------------------------------------- account


def account_file(settings):
    """Claude Code's global config file for the active config dir.

    That is ~/.claude.json by default, or <CLAUDE_CONFIG_DIR>/.claude.json when
    a config dir is set; a legacy <config dir>/.config.json wins if present.
    """
    legacy = os.path.join(settings.config_dir, ".config.json")
    if os.path.isfile(legacy):
        return legacy
    if settings.config_dir_from_env:
        return os.path.join(settings.config_dir, ".claude.json")
    return os.path.join(os.path.expanduser("~"), ".claude.json")


def read_oauth_account(path):
    """The "oauthAccount" object from Claude Code's config file, or None.

    Only that one object is decoded, by locating its key and decoding the
    value in place; nothing else in the file is parsed or kept. The object
    holds identity fields (emailAddress, displayName, organizationName...),
    not tokens: those live in .credentials.json or the macOS Keychain, which
    this script never opens.
    """
    info = os.stat(path)
    if not stat.S_ISREG(info.st_mode) or info.st_size > ACCOUNT_MAX_BYTES:
        return None
    with open(path, "rb") as handle:
        text = handle.read().decode("utf-8", "replace")
    decoder = json.JSONDecoder()
    start = 0
    while True:
        index = text.find(ACCOUNT_KEY, start)
        if index < 0:
            return None
        start = index + len(ACCOUNT_KEY)
        colon = ACCOUNT_COLON_RE.match(text, start)
        if not colon:
            continue
        try:
            value = decoder.raw_decode(text, colon.end())[0]
        except ValueError:
            continue
        if isinstance(value, dict) and (
            get_str(value, "emailAddress") or get_str(value, "organizationName")
        ):
            return value


def account_label(settings):
    """The signed-in account, shown as the email's user part by default."""
    mode = settings.account_mode
    if mode == "off":
        return None
    path = account_file(settings)
    if not os.path.isfile(path):
        return None
    account = read_oauth_account(path)
    if account is None:
        return None
    email = get_str(account, "emailAddress") or ""
    org = get_str(account, "organizationName") or ""
    if mode == "email":
        label = email
    elif mode == "org":
        label = org or email.split("@", 1)[0]
    else:
        label = email.split("@", 1)[0]
    label = label.strip()
    return label[:40] if label else None


# -------------------------------------------------------------------- git


def git_env():
    env = dict(os.environ)
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["LC_ALL"] = "C"
    return env


def xcode_tools_installed():
    """True if `xcode-select -p` finds a developer directory."""
    try:
        proc = subprocess.run(
            ["xcode-select", "-p"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=XCODE_SELECT_TIMEOUT,
        )
    except (subprocess.TimeoutExpired, OSError):
        return False
    return proc.returncode == 0


def find_git():
    """Path of the git to run, or None when there is no usable git.

    The macOS /usr/bin/git stub counts as missing unless the Command Line
    Tools are installed, so a refresh never pops the install dialog.
    """
    git = shutil.which("git")
    if not git:
        return None
    if (
        sys.platform == "darwin"
        and os.path.normpath(git) == MACOS_GIT_STUB
        and not xcode_tools_installed()
    ):
        return None
    return git


def run_git(git, args, timeout):
    """Run git quietly; returns (exit code, stdout text)."""
    proc = subprocess.run(
        [git] + args,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env=git_env(),
        timeout=timeout,
    )
    return proc.returncode, proc.stdout.decode("utf-8", "replace")


def parse_porcelain(text):
    """GitInfo from `git status --porcelain=v2 --branch` output."""
    head = oid = None
    ahead = behind = 0
    dirty = False
    for line in text.splitlines():
        if line.startswith("# branch.head "):
            head = line[len("# branch.head "):].strip()
        elif line.startswith("# branch.oid "):
            oid = line[len("# branch.oid "):].strip()
        elif line.startswith("# branch.ab "):
            for part in line[len("# branch.ab "):].split():
                try:
                    count = abs(int(part[1:]))
                except ValueError:
                    continue
                if part.startswith("+"):
                    ahead = count
                elif part.startswith("-"):
                    behind = count
        elif line and not line.startswith("#"):
            dirty = True
    if not head:
        return None
    if head == "(detached)" and oid and oid != "(initial)":
        head = "(" + oid[:7] + ")"
    return GitInfo(head, "*" if dirty else "", ahead, behind)


def git_info(cwd):
    """Branch, dirty marker and ahead/behind counts, or None outside a repo."""
    if not os.path.isdir(cwd):
        return None
    git = find_git()
    if git is None:
        return None
    status = [
        "-C", cwd, "--no-optional-locks", "status",
        "--porcelain=v2", "--branch", "--untracked-files=normal",
    ]
    try:
        code, out = run_git(git, status, GIT_TIMEOUT)
    except subprocess.TimeoutExpired:
        return git_branch_only(git, cwd)
    except OSError:
        return None
    return parse_porcelain(out) if code == 0 else None


def git_branch_only(git, cwd):
    """Cheap fallback when `git status` is too slow: branch, dirty unknown."""
    try:
        code, out = run_git(
            git,
            ["-C", cwd, "symbolic-ref", "--short", "-q", "HEAD"],
            GIT_FALLBACK_TIMEOUT,
        )
    except (subprocess.TimeoutExpired, OSError):
        return None
    branch = out.strip()
    if code != 0 or not branch:
        return None
    return GitInfo(branch, "?", 0, 0)


# ----------------------------------------------------------------- limits


def is_window_key(key):
    return (
        key in FIXED_WINDOWS
        or key == SPEND_WINDOW
        or (isinstance(key, str) and bool(MODEL_WINDOW_RE.match(key)))
    )


def clean_window(key, value):
    """The cacheable fields of one rate-limit window, or None if unusable."""
    if not isinstance(value, dict) or not is_num(value.get("used_percentage")):
        return None
    window = {"used_percentage": value["used_percentage"]}
    if is_num(value.get("resets_at")):
        window["resets_at"] = value["resets_at"]
    if key == SPEND_WINDOW:
        for field in ("used_usd", "limit_usd"):
            if is_num(value.get(field)):
                window[field] = value[field]
        period = value.get("period")
        if isinstance(period, str) and period:
            window["period"] = period[:32]
    return window


def payload_windows(payload):
    windows = {}
    for key, value in get_dict(payload, "rate_limits").items():
        if is_window_key(key):
            window = clean_window(key, value)
            if window:
                windows[key] = window
    return windows


def cache_dir(tmpdir):
    """This user's private cache dir, or None when it cannot be trusted."""
    getuid = getattr(os, "getuid", None)
    if getuid is None:
        return None
    uid = getuid()
    path = os.path.join(tmpdir, "claude-statusline-%d" % uid)
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    except OSError:
        return None
    try:
        info = os.lstat(path)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid:
            return None
        if stat.S_IMODE(info.st_mode) != 0o700:
            os.chmod(path, 0o700)
    except OSError:
        return None
    return path


def cache_path(settings):
    """One cache file per config dir, because limits belong to an account."""
    directory = cache_dir(settings.tmpdir)
    if directory is None:
        return None
    profile = os.path.normpath(settings.config_dir).encode("utf-8", "surrogateescape")
    key = hashlib.sha256(profile).hexdigest()[:12]
    return os.path.join(directory, "limits-%s.json" % key)


def read_cache(path, now):
    """(windows, needs_rewrite) from the cache file; bad data reads as empty."""
    try:
        with open(path, "rb") as handle:
            data = json.loads(handle.read(1 << 16).decode("utf-8"))
    except FileNotFoundError:
        return {}, False
    except Exception:
        return {}, True
    if not isinstance(data, dict) or data.get("version") != CACHE_VERSION:
        return {}, True
    stored = data.get("windows")
    if not isinstance(stored, dict):
        return {}, True
    windows = {}
    rewrite = False
    for key, value in stored.items():
        window = clean_window(key, value) if is_window_key(key) else None
        observed = value.get("observed_at") if isinstance(value, dict) else None
        if window is None or not is_num(observed) or now - observed > CACHE_MAX_AGE:
            rewrite = True
            continue
        window["observed_at"] = observed
        windows[key] = window
    return windows, rewrite


def write_cache(path, windows):
    """Replace the cache file atomically with a private (0600) copy."""
    import tempfile

    data = json.dumps(
        {"version": CACHE_VERSION, "windows": windows},
        sort_keys=True,
        separators=(",", ":"),
    )
    fd, tmp = tempfile.mkstemp(
        prefix="limits-", suffix=".tmp.json", dir=os.path.dirname(path)
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(data + "\n")
            os.fchmod(handle.fileno(), 0o600)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def window_changed(old, new, now, ttl):
    if old is None:
        return True
    fields = ("used_percentage", "resets_at", "used_usd", "limit_usd", "period")
    if any(old.get(field) != new.get(field) for field in fields):
        return True
    return now - old["observed_at"] > ttl // 2


def merge_windows(live, cached, now, ttl):
    """Combine live and cached windows.

    Returns ({key: (window, state)}, updated cache, whether it changed).
    """
    shown = {}
    updated = dict(cached)
    changed = False
    for key, window in live.items():
        shown[key] = (window, FRESH)
        if window_changed(cached.get(key), window, now, ttl):
            updated[key] = dict(window, observed_at=now)
            changed = True
    for key, window in cached.items():
        if key in live:
            continue
        resets_at = window.get("resets_at")
        if resets_at is not None and resets_at <= now:
            state = EXPIRED
        elif now - window["observed_at"] < ttl:
            state = FRESH
        else:
            state = STALE
        shown[key] = (window, state)
    return shown, updated, changed


def select_windows(shown, mode, family):
    """Ordered [(key, window, state)]: 5H, 7D, per-model windows, Spend."""
    keys = [key for key in FIXED_WINDOWS if key in shown]
    per_model = sorted(key for key in shown if MODEL_WINDOW_RE.match(key))
    if mode == "current":
        wanted = MODEL_WINDOW_PREFIX + family if family else None
        per_model = [key for key in per_model if key == wanted]
    elif mode == "off":
        per_model = []
    keys.extend(per_model)
    if SPEND_WINDOW in shown:
        keys.append(SPEND_WINDOW)
    return [(key,) + shown[key] for key in keys]


def collect_limits(payload, settings, family):
    live = payload_windows(payload)
    path = attempt(None, cache_path, settings)
    cached, rewrite = read_cache(path, settings.now) if path else ({}, False)
    shown, updated, changed = merge_windows(
        live, cached, settings.now, settings.cache_ttl
    )
    if path and (changed or rewrite):
        attempt(None, write_cache, path, updated)
    return select_windows(shown, settings.model_limits, family)


# -------------------------------------------------------------- rendering


class Style(object):
    """Glyph set and colouring for one output mode."""

    def __init__(self, ascii_mode, color):
        self.ascii = ascii_mode
        self.color = color

    def paint(self, text, code):
        if not text or not code or not self.color:
            return text
        return code + text + RESET

    def inline(self, text, code, outer):
        """Colour a span inside a segment painted `outer`, then resume it."""
        if not text or not code or not self.color:
            return text
        return code + text + RESET + outer

    def clean(self, text):
        return clean_text(text, self.ascii)


class Layout(object):
    """Which optional parts are shown; flags are cleared to save width."""

    def __init__(self):
        self.countdowns = True
        self.extra_windows = True
        self.context_bar = True
        self.profile = True
        self.account = True
        self.effort = True


class Facts(object):
    """Everything gathered for one run, before formatting."""

    def __init__(self, now):
        self.now = now
        self.dir_label = "?"
        self.git = None
        self.profile = None
        self.account = None
        self.model = None
        self.effort = None
        self.context = None
        self.limits = []


def seg_dir(label, st):
    return st.paint(("" if st.ascii else "📂 ") + st.clean(label), CYAN)


def seg_git(git, st):
    if git is None:
        return ""
    out = st.paint(("git:" if st.ascii else "⎇ ") + st.clean(git.branch), BRIGHT_YELLOW)
    out += st.paint(git.dirty, RED)
    ab = ""
    if git.ahead:
        ab += ("+" if st.ascii else "↑") + str(git.ahead)
    if git.behind:
        ab += ("-" if st.ascii else "↓") + str(git.behind)
    if ab:
        out += st.paint(" " + ab, GREY)
    return out


def seg_profile(label, st):
    if not label:
        return ""
    text = st.clean(label)
    return st.paint(("[%s]" % text) if st.ascii else ("◆ " + text), BRIGHT_GREEN)


def seg_account(label, st):
    if not label:
        return ""
    return st.paint(("acct:" if st.ascii else "👤 ") + st.clean(label), WHITE)


def seg_model(model, effort, st, show_effort):
    if not model:
        return ""
    out = st.paint(("" if st.ascii else "★ ") + st.clean(model), MAGENTA)
    if effort and show_effort:
        level = st.paint(st.clean(effort), MAGENTA)
        if st.ascii:
            out += " " + st.paint("(", GREY) + level + st.paint(")", GREY)
        else:
            out += " " + st.paint("·", GREY) + " " + level
    return out


def seg_context(percent, st, with_bar):
    if percent is None:
        return ""
    n = round_half_up(percent)
    colour = RED if n > 70 else (YELLOW if n >= 50 else GREEN)
    if with_bar:
        filled = min(10, max(0, n // 10))
        full, empty = ("#", "-") if st.ascii else ("█", "░")
        bar = full * filled + empty * (10 - filled)
        text = ("ctx [%s] %d%%" if st.ascii else "🧠 Context [%s] %d%%") % (bar, n)
    else:
        text = ("ctx %d%%" if st.ascii else "🧠 %d%%") % n
    return st.paint(text, colour)


def window_label(key):
    if key == "five_hour":
        return "5H"
    if key == "seven_day":
        return "7D"
    if key == SPEND_WINDOW:
        return "Spend"
    return key[len(MODEL_WINDOW_PREFIX):].replace("_", " ").title() + " 7D"


def format_window(key, window, state, now, st, with_countdown):
    """One window, e.g. "5H: 23% ↻ 2h 5m", "7D: ~61% (3d 3h)" or "5H: --"."""
    pct = round_half_up(window["used_percentage"])
    if state == EXPIRED:
        value, colour = "--", GREY
    elif state == STALE:
        value, colour = "~%d%%" % pct, GREY
    else:
        value = "%d%%" % pct
        colour = RED if pct >= 95 else (YELLOW if pct >= 80 else None)
    text = window_label(key) + ": " + st.inline(value, colour, BRIGHT_BLUE)
    if state == EXPIRED:
        return text
    used, limit = window.get("used_usd"), window.get("limit_usd")
    if key == SPEND_WINDOW and is_num(used) and is_num(limit):
        dollars = " ($%d/$%d)" % (round_half_up(used), round_half_up(limit))
        text += st.inline(dollars, GREY if state == STALE else None, BRIGHT_BLUE)
    resets_at = window.get("resets_at")
    if with_countdown and is_num(resets_at):
        left = countdown(resets_at - now)
        text += (" (%s)" % left) if st.ascii else (" ↻ " + left)
    return text


def seg_limits(facts, st, layout):
    parts = []
    for key, window, state in facts.limits:
        if not layout.extra_windows and key not in FIXED_WINDOWS:
            continue
        parts.append(format_window(key, window, state, facts.now, st, layout.countdowns))
    if not parts:
        return ""
    prefix = "limits " if st.ascii else "⏳ Claude Limits - "
    return st.paint(prefix + ", ".join(parts), BRIGHT_BLUE)


def render(facts, st, layout):
    head = [
        seg_dir(facts.dir_label, st),
        seg_git(facts.git, st),
        seg_profile(facts.profile, st) if layout.profile else "",
        seg_account(facts.account, st) if layout.account else "",
        seg_model(facts.model, facts.effort, st, layout.effort),
    ]
    tails = [
        seg_context(facts.context, st, layout.context_bar),
        seg_limits(facts, st, layout),
    ]
    line = "  ".join(part for part in head if part)
    for tail in tails:
        if tail:
            line += "  |  " + tail
    return line


def fit_to_width(facts, st, columns):
    """Render, dropping optional detail step by step until the line fits."""
    layout = Layout()
    line = render(facts, st, layout)
    if not columns:
        return line
    budget = columns - 4
    for step in DEGRADE_STEPS:
        if visible_width(line) <= budget:
            break
        setattr(layout, step, False)
        line = render(facts, st, layout)
    return line


# ------------------------------------------------------------------- main


def gather(payload, settings, facts):
    """Fill facts; each source fails on its own without hiding the others."""
    cwd = payload_cwd(payload)
    facts.dir_label = dir_label(cwd)
    if settings.git:
        facts.git = attempt(None, git_info, cwd)
    facts.profile = attempt(None, profile_label, settings)
    facts.account = attempt(None, account_label, settings)
    facts.model, family = attempt((None, None), model_info, payload)
    facts.effort = attempt(None, effort_level, payload)
    facts.context = attempt(None, context_percent, payload)
    facts.limits = attempt([], collect_limits, payload, settings, family)


def emit(line):
    """Write one line to stdout, quietly surviving a closed pipe."""
    data = (line.replace("\n", " ") + "\n").encode("utf-8", "replace")
    try:
        sys.stdout.buffer.write(data)
        sys.stdout.flush()
    except Exception:
        try:
            # Point stdout at /dev/null so the flush at exit cannot fail too.
            devnull = os.open(os.devnull, os.O_WRONLY)
            os.dup2(devnull, sys.stdout.fileno())
        except Exception:
            pass


def fallback_line(facts):
    if facts is not None and facts.dir_label != "?":
        return facts.dir_label
    try:
        return os.path.basename(os.getcwd()) or "/"
    except Exception:
        return "claude-statusline"


def main(argv):
    if sys.version_info < (3, 8):
        emit("claude-statusline: needs Python 3.8+")
        return
    if "--version" in argv:
        emit("claude-statusline " + VERSION)
        return
    facts = None
    try:
        payload = read_payload()
        settings = Settings(os.environ)
        facts = Facts(settings.now)
        gather(payload, settings, facts)
        line = fit_to_width(facts, Style(settings.ascii, settings.color), settings.columns)
    except Exception:
        report_error()
        line = fallback_line(facts)
    emit(line)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except BaseException:
        report_error()
    sys.exit(0)
