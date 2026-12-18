# claude-statusline

A one-line status bar for Claude Code: folder, git state, profile, signed-in account, model and
effort, context window, and your 5-hour / 7-day usage limits with countdowns. Python 3 standard library and POSIX
`sh` only, on macOS and Linux.

## Example output

Default (colour, emoji):

```
📂 myproj  ⎇ main* ↑1  ◆ work  👤 jane.doe  ★ Fable 5.2 · xhigh  |  🧠 Context [████░░░░░░] 43%  |  ⏳ Claude Limits - 5H: 23% ↻ 2h 5m, 7D: 61% ↻ 3d 3h, Fable 7D: 12% ↻ 3d 3h
```

ASCII mode (`CLAUDE_STATUSLINE_ASCII=1`), for terminals without emoji or Nerd Font glyphs:

```
myproj  git:main* +1  [work]  acct:jane.doe  Fable 5.2 (xhigh)  |  ctx [####------] 43%  |  limits 5H: 23% (2h 5m), 7D: 61% (3d 3h), Fable 7D: 12% (3d 3h)
```

| Segment | Meaning |
|---|---|
| `📂 myproj` | Current folder (`~` for your home directory). |
| `⎇ main* ↑1` | Git branch. `*` = uncommitted changes or untracked files, `?` = git was too slow to tell, `↑N`/`↓N` = commits ahead of / behind upstream, `(abc1234)` = detached HEAD. |
| `◆ work` | Profile label, derived from the Claude Code config dir. Hidden for the default `~/.claude`. |
| `👤 jane.doe` | Signed-in Claude account: by default the part of its email before `@` (see [Account](#account)). Hidden when there is no Claude.ai login. |
| `★ Fable 5.2 · xhigh` | Model, and reasoning effort when the model has one. |
| `🧠 Context [...] 43%` | Context window used. Green below 50%, yellow 50-70%, red above 70%. |
| `⏳ Claude Limits - ...` | Usage windows with time until reset. A window turns yellow at 80% and red at 95%. |

A segment with no data is hidden together with its separator.

## Features

- **Limits readout with graceful fallback.** 5H and 7D windows, per-model weekly windows (for
  example Fable, Opus, Sonnet) and gateway spend limits, with countdowns. A short per-profile cache
  keeps the readout visible when Claude Code briefly omits it; old readings are marked `~` and
  windows that have reset since are shown as `--`.
- **Git state.** Branch, dirty marker, ahead/behind counts, detached HEAD. Uses
  `git --no-optional-locks` with a 1 s timeout, so it never takes a busy repo's index lock or
  hangs on a huge repo.
- **Profile label** derived from `CLAUDE_CONFIG_DIR` (or its alias `CLAUDE_CODE_CONFIG_DIR`).
- **Signed-in account** (user part of the email, full email, or organisation), read from Claude
  Code's own config file without touching credentials or tokens.
- **Context window %** from `context_window.used_percentage`, or computed from the token counts
  when only those are present.
- **ASCII mode** (pure 7-bit output, no special font) and **`NO_COLOR`** support.
- **Fits narrow terminals.** Honours `COLUMNS` and drops detail step by step when the line is too
  wide.
- **Fails quietly.** Bad or empty input, missing git, a missing field: it still prints
  one line and exits 0.
- **Safe installer.** Merges a single key into `settings.json`, backs it up first, is idempotent,
  and `--uninstall` restores the status line you had before.

## Requirements

- macOS or Linux (on Windows, use WSL).
- Python 3.8 or newer. Standard library only; nothing to `pip install`.
- `git` (optional, for the git segment).
- macOS: `/usr/bin/python3` only works once the Xcode Command Line Tools are installed
  (`xcode-select --install`). Alternatively, use Python from Homebrew or python.org.

## Install

```sh
git clone https://github.com/shubhankarmondal/claude-statusline.git
cd claude-statusline
sh install.sh
```

Then restart Claude Code. The status line loads at startup; the limits segment needs a first
response in the session (see [How the 5H/7D readout works](#how-the-5h7d-readout-works)).

| Option | Effect |
|---|---|
| `--config-dir DIR` | Install into another Claude Code config dir (profile). Default: `$CLAUDE_CONFIG_DIR`, else `$CLAUDE_CODE_CONFIG_DIR`, else `~/.claude`. |
| `--dry-run` | Print what would be done and change nothing. |
| `--uninstall` | Remove it again (see [Uninstall](#uninstall)). |
| `-h`, `--help` | Show usage. |

```sh
sh install.sh --dry-run                       # preview
sh install.sh --config-dir ~/.claude-work     # a second profile
```

What `install.sh` does:

1. Checks that `settings.json` (if it exists) is a valid JSON object. If not, it exits with an
   error and changes nothing.
2. Copies `statusline.py` and `statusline.sh` to `<config_dir>/claude-statusline/` (mode 755).
3. Backs up `settings.json` to `settings.json.bak-claude-statusline-<YYYYmmddHHMMSS>`, unless
   nothing would change.
4. Sets the `statusLine` key and leaves every other key untouched:
   ```json
   "statusLine": {
     "type": "command",
     "command": "sh <config_dir>/claude-statusline/statusline.sh",
     "padding": 0
   }
   ```
   with `<config_dir>` written as an absolute path (shell-quoted if it contains spaces).
   If you already had a different status line, its exact value is saved to
   `<config_dir>/claude-statusline/previous-statusline.json` first. If this status line is
   already installed, only `type` and `command` are rewritten; your other `statusLine` keys
   (such as `refreshInterval` or `padding`) are kept.

Running it again is safe and gives the same result. To update, pull and re-run:

```sh
git pull && sh install.sh
```

## Uninstall

```sh
sh install.sh --uninstall
```

Add `--config-dir DIR` for a profile you installed with `--config-dir`; `--dry-run` works here
too. If `settings.json` points at this status line, the uninstaller backs the file up, then
restores your previous status line from `previous-statusline.json`, or removes the `statusLine`
key if there was none. A status line that is not this one is left alone. It then deletes the
installed files (and the folder, if empty) and this user's limits cache. Running it twice is
harmless.

## Manual setup

Copy the two scripts anywhere, for example:

```sh
mkdir -p ~/.claude/claude-statusline
cp statusline.py statusline.sh ~/.claude/claude-statusline/
chmod 755 ~/.claude/claude-statusline/statusline.py ~/.claude/claude-statusline/statusline.sh
```

Then add this to `~/.claude/settings.json`, with the absolute path to `statusline.sh`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "sh /absolute/path/to/claude-statusline/statusline.sh",
    "padding": 0,
    "refreshInterval": 60
  }
}
```

`refreshInterval` is optional. Claude Code then also re-runs the command every N seconds, so the
countdowns keep ticking between messages; without it, the line refreshes when the conversation
updates.

## Configuration

Everything is controlled by environment variables. Export them in the shell you start `claude`
from, or put them in the `env` block of `settings.json` (Claude Code passes its environment to the
status line command):

```json
{
  "env": {
    "CLAUDE_STATUSLINE_ASCII": "1"
  }
}
```

Prefer this over prefixing the `command`: re-running `install.sh` rewrites `command`.

Boolean values: `1`, `true`, `yes`, `on` enable; `0`, `false`, `no`, `off` disable (any case).
Anything else means the default.

| Variable | Default | Effect |
|---|---|---|
| `CLAUDE_STATUSLINE_ASCII` | off | Truthy: ASCII mode. Output is pure 7-bit printable ASCII (no emoji, box or arrow characters); no Nerd Font or emoji font needed. |
| `NO_COLOR` | unset | Any non-empty value: no ANSI colour escapes. |
| `CLAUDE_STATUSLINE_NO_COLOR` | off | Truthy: same as `NO_COLOR`, for this status line only. |
| `CLAUDE_STATUSLINE_CACHE_TTL` | `300` | Seconds a cached limits reading counts as fresh (integer, 0 or more). Older readings are shown as stale (`~`). |
| `CLAUDE_STATUSLINE_MODEL_LIMITS` | `current` | Which per-model weekly windows from the payload (`rate_limits.seven_day_<name>`, e.g. Fable/Opus/Sonnet) to show: `current` = only the active model's family; `all` = every one; `off` = none. |
| `CLAUDE_STATUSLINE_PROFILE` | unset | Override the profile label; `-` hides it. |
| `CLAUDE_STATUSLINE_ACCOUNT` | `user` | Signed-in account: `user` = email before the `@`; `email` = full email; `org` = organisation name; `off` (or any falsy value) = hidden. |
| `CLAUDE_STATUSLINE_GIT` | on | Falsy: no git calls and no git segment. |
| `CLAUDE_STATUSLINE_PYTHON` | unset | Interpreter `statusline.sh` uses instead of `python3`. |
| `CLAUDE_STATUSLINE_DEBUG` | off | Truthy: write errors and tracebacks to stderr (Claude Code ignores stderr). |
| `CLAUDE_STATUSLINE_NOW` | unset | **Test-only.** Integer epoch seconds used as "now" for countdowns, cache ages and resets. |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | Claude Code's config dir. Sets the profile label, where the account is read from, and the cache key. |
| `CLAUDE_CODE_CONFIG_DIR` | unset | Accepted alias, used only when `CLAUDE_CONFIG_DIR` is unset or empty. |

`COLUMNS`, which Claude Code sets for the status line, is honoured for width (see
[ASCII mode, colour and width](#ascii-mode-colour-and-width)).

## How the 5H/7D readout works

Claude Code sends a JSON payload on stdin on every refresh. With a Claude.ai Pro/Max/Ultra
subscription, or behind a Claude gateway that sets a spend limit, the payload includes
`rate_limits` once the session's first response has arrived:

| Payload key | Label |
|---|---|
| `rate_limits.five_hour` | `5H` |
| `rate_limits.seven_day` | `7D` |
| `rate_limits.seven_day_<name>`, e.g. `seven_day_fable` | `Fable 7D` (per-model weekly window) |
| `rate_limits.spend_limit` | `Spend` |

When a window is in the payload it is shown live and recorded in a short per-profile cache. When
it is missing (for example at session start, or briefly between updates), the last cached reading
is shown instead:

| Shown | Meaning |
|---|---|
| `5H: 23%` | Live, or cached less than `CLAUDE_STATUSLINE_CACHE_TTL` seconds ago (default 300). |
| `5H: ~23%` | Cached reading older than the TTL (stale). |
| `5H: --` | That window has reset since it was last seen; no countdown until a new reading arrives. |

Cached readings older than 8 days are discarded.

- **Per-model weekly windows** (such as Fable, Opus or Sonnet) are shown when the payload carries
  them. By default only the window for the active model's family is shown; set
  `CLAUDE_STATUSLINE_MODEL_LIMITS=all` to show every one or `off` to hide them.
- **Spend** appears behind a Claude gateway that sets a spend limit, for example
  `Spend: 63% ($314/$500)` (whole dollars; can exceed 100%).
- **API-key, Bedrock and Vertex sessions** have no subscription limits, so there is no limits
  segment.

## Privacy

- No credentials, no Keychain, no network. Everything comes from the stdin payload, environment
  variables, `git status` in the current folder, and the account block described below. It never
  opens `.credentials.json`, the macOS Keychain, history or transcripts.
- The account segment reads Claude Code's global config file (`~/.claude.json`, or
  `$CLAUDE_CONFIG_DIR/.claude.json` for a custom config dir) and decodes only its `oauthAccount`
  object: email, display name and organisation, which contain no tokens. Nothing else in that
  file is parsed, and nothing from it is cached or written anywhere. `CLAUDE_STATUSLINE_ACCOUNT=off`
  stops the file being read at all.
- The cache holds only percentages, reset and observation timestamps, and the spend numbers. It
  lives in a per-user directory, `${TMPDIR:-/tmp}/claude-statusline-<uid>/` (mode 0700, files
  0600, atomic writes). If that directory is a symlink or owned by someone else, the status line
  runs without a cache.
- The installer touches only `settings.json` (backed up first) and its own
  `<config_dir>/claude-statusline/` folder. `--uninstall` also removes this user's cache files.

## Profiles

If you run several Claude Code accounts with separate config dirs (`CLAUDE_CONFIG_DIR=...`), the
status line shows which one is active:

| Config dir | Label |
|---|---|
| `~/.claude` (default) | hidden |
| `~/.claude-work` | `work` |
| `~/claude_personal` | `personal` |
| `~/profiles/acme` | `acme` |
| `~/work/.claude` | `work` |

The label is the folder name with leading dots and a leading `claude` (plus one `-`, `_` or `.`)
removed. If nothing is left, the parent folder's name is used, then `custom`. It is cut to 20
characters. `CLAUDE_STATUSLINE_PROFILE=name` sets it explicitly; `CLAUDE_STATUSLINE_PROFILE=-`
hides it.

`CLAUDE_CODE_CONFIG_DIR` is accepted as an alias when `CLAUDE_CONFIG_DIR` is unset or empty. Each
config dir has its own limits cache, because limits are per account. Install into each profile
you use:

```sh
sh install.sh --config-dir ~/.claude-work
CLAUDE_CONFIG_DIR=~/.claude-work claude
```

## Account

The `👤` segment shows which Claude account is signed in, so you can tell profiles and logins
apart at a glance. Claude Code keeps the signed-in account's identity (email, display name,
organisation) in the `oauthAccount` block of its global config file:

| Config dir | File read |
|---|---|
| default (`CLAUDE_CONFIG_DIR` unset) | `~/.claude.json` |
| `CLAUDE_CONFIG_DIR=DIR` (or the `CLAUDE_CODE_CONFIG_DIR` alias) | `DIR/.claude.json` |

| `CLAUDE_STATUSLINE_ACCOUNT` | Shown for `jane.doe@example.com` at Example Org |
|---|---|
| `user` (default) | `👤 jane.doe` |
| `email` | `👤 jane.doe@example.com` |
| `org` | `👤 Example Org` (falls back to the user part) |
| `off` | hidden, and the file is not read |

The segment is hidden for API-key, Bedrock and Vertex sessions (no `oauthAccount`), and when the
file is missing or unreadable. OAuth tokens live elsewhere (`.credentials.json` or the macOS
Keychain), and the status line never opens either. In ASCII mode the segment reads `acct:jane.doe`.

## ASCII mode, colour and width

`CLAUDE_STATUSLINE_ASCII=1` swaps every symbol for plain text:

| Default | ASCII |
|---|---|
| `📂 myproj` | `myproj` |
| `⎇ main* ↑2↓1` | `git:main* +2-1` |
| `◆ work` | `[work]` |
| `👤 jane.doe` | `acct:jane.doe` |
| `★ Fable 5.2 · xhigh` | `Fable 5.2 (xhigh)` |
| `🧠 Context [████░░░░░░] 43%` | `ctx [####------] 43%` |
| `⏳ Claude Limits - 5H: 23% ↻ 2h 5m` | `limits 5H: 23% (2h 5m)` |

In ASCII mode, any non-ASCII character in the folder, branch, model, profile or account name becomes `?`.

`NO_COLOR=1` (or `CLAUDE_STATUSLINE_NO_COLOR=1`) turns off colours. Colour and ASCII mode are
independent, so any combination works.

When `COLUMNS` is set and the line is wider than `COLUMNS - 4`, detail is dropped in this order
until it fits or nothing more can go: countdowns, per-model and Spend windows, the context bar
(leaving just the percentage), the profile label, the account, the effort.

## Portability

- Shell scripts are POSIX `sh` (tested with `dash` and macOS `/bin/sh`): no Bash 4 features and no
  GNU-only flags.
- JSON, timestamps and caching are done in Python (3.8+, standard library only); no `jq`.
- On macOS, the launcher treats `/usr/bin/python3` as missing when the Command Line Tools are not
  installed, so the line never triggers the install dialog on each refresh.
- Windows: use WSL.

## Troubleshooting

**Blank or missing status line.** Run the smoke test from the clone (`sh tests/smoke-test.sh`),
then run the installed copy by hand with debugging on:

```sh
printf '{"model":{"display_name":"Fable 5.2"},"context_window":{"used_percentage":42.6}}\n' \
  | CLAUDE_STATUSLINE_DEBUG=1 sh ~/.claude/claude-statusline/statusline.sh
```

Use your config dir in place of `~/.claude` if you installed elsewhere. Also check that
`settings.json` has the `statusLine` key; Claude Code skips status line commands while
`disableAllHooks` is true or before the folder's workspace trust is accepted.

**`(claude-statusline: python3 not found)`.** No usable `python3` on the `PATH` Claude Code
inherits. Install Python 3.8+ (on macOS: `xcode-select --install`, or Homebrew/python.org), or
point `CLAUDE_STATUSLINE_PYTHON` at an interpreter.

**`claude-statusline: needs Python 3.8+`.** The `python3` found is too old; set
`CLAUDE_STATUSLINE_PYTHON` to a newer one.

**No limits segment.** You are on API-key, Bedrock or Vertex auth (no subscription limits), or
no response has arrived yet in this session and there is no cached reading for this profile.

**`~` or `--` in the limits.** A cached reading is being shown; see
[How the 5H/7D readout works](#how-the-5h7d-readout-works).

**Boxes, tofu or misaligned symbols.** Your terminal font lacks the glyphs. Set
`CLAUDE_STATUSLINE_ASCII=1`.

**`?` after the branch name.** `git status` took longer than 1 s (very large repo). The branch
is still shown; `CLAUDE_STATUSLINE_GIT=0` turns the git segment off entirely.

## Testing

```sh
sh tests/smoke-test.sh      # renders sample JSON payloads and checks the output
sh tests/install-test.sh    # installs, reinstalls and uninstalls into a temporary config dir
python3 statusline.py --version
```

Both test scripts run in throwaway temporary directories (temporary `HOME`, `TMPDIR` and config
dir) and never touch your real Claude Code settings. Git checks are skipped if `git` is not
installed. CI runs them on Ubuntu and macOS, under `dash`, with `shellcheck`, and on Python 3.8 (the oldest supported version).

## License

MIT. See [LICENSE](LICENSE).
