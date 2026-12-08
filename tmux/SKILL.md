---
name: tmux
description: >
  Control interactive CLI programs and REPLs inside an isolated private-socket tmux
  session by sending keystrokes, synchronizing on prompts, and capturing pane output.
  Use whenever the user asks to operate tmux, split panes, start or drive an interactive
  REPL or TTY tool (python3, ipdb, node, psql, mysql, sqlite3, ssh, lldb, interactive
  shell), or send keystrokes/control keys to a live terminal program — including Chinese
  prompts like 操作 tmux、分屏、启动交互式终端/REPL、向交互式命令行发输入、用 lldb 调试.
  Do NOT use for Linux ELF / pwndbg / pwntools debugging (use the `pwndbg` skill instead),
  and do NOT use for fire-and-forget long-running builds, test suites, or background
  daemons that do not require interactive keystrokes (use the `tmux-guide` skill instead).
compatibility: Requires Linux or macOS with stock tmux and bash.
license: MIT
---

# tmux — Interactive TTY Controller

Drive interactive terminal programs on a **private tmux socket** so agent sessions stay
completely isolated from the user's personal tmux server and custom `.tmux.conf`.

> Script paths below are relative to this skill's directory.

## Choose the Right Skill

| Need | Skill |
|---|---|
| Interactive REPL or TTY app (`python3`, `ipdb`, `psql`, `mysql`, `node`, `ssh`, `lldb`, multi-pane TUI) | **This skill (`tmux`)** |
| Non-interactive long task (>2 min build/test/train) or background daemon (dev server, port forward) | **`tmux-guide`** |
| Linux ELF / `pwndbg` / `gdb` / `pwntools` dynamic debugging | **`pwndbg`** |

## 1. Quickstart (Private Socket)

```bash
SOCKET_DIR="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}"
mkdir -p "$SOCKET_DIR"
SOCKET="$SOCKET_DIR/claude.sock"
SESSION=claude-py                                     # short slug; no spaces

tmux -f /dev/null -S "$SOCKET" new-session -d -s "$SESSION" -n main -x 200 -y 50
tmux -S "$SOCKET" send-keys -t "$SESSION":0.0 -l -- 'PYTHON_BASIC_REPL=1 python3 -q'
tmux -S "$SOCKET" send-keys -t "$SESSION":0.0 Enter
./scripts/wait-for-text.sh -S "$SOCKET" -t "$SESSION":0.0 -p '^>>>' -T 15
tmux -S "$SOCKET" send-keys -t "$SESSION":0.0 -l -- 'print(2 + 2)'
tmux -S "$SOCKET" send-keys -t "$SESSION":0.0 Enter
./scripts/wait-for-text.sh -S "$SOCKET" -t "$SESSION":0.0 -p '^4$' -T 10
tmux -S "$SOCKET" capture-pane -p -J -t "$SESSION":0.0 -S -200
tmux -S "$SOCKET" kill-session -t "$SESSION"
```

Right after starting a session, always print copy-pasteable monitor commands for the user
(never `attach` from an agent shell — interactive attach hangs non-TTY tool calls):

```text
To watch this session (read-only):
  tmux -S "/tmp/claude-tmux-sockets/claude.sock" attach -r -t claude-py

To snapshot output once:
  tmux -S "/tmp/claude-tmux-sockets/claude.sock" capture-pane -p -J -t claude-py:0.0 -S -200
```

## 2. Core Conventions & Footguns

- **Always use `-S "$SOCKET"`, never `-L "$SOCKET"`.** `-S` takes a filesystem path
  (`$CLAUDE_TMUX_SOCKET_DIR/claude.sock`); `-L` takes a bare socket name and fails on paths
  containing `/`. Keep all agent sockets under `CLAUDE_TMUX_SOCKET_DIR` (default
  `${TMPDIR:-/tmp}/claude-tmux-sockets`) so sessions stay discoverable and easy to clean up.
- **Use `-f /dev/null` when starting a new server** so a user's personal tmux keybindings,
  status bars, or default-shell hooks do not alter pane behavior; drop `-f /dev/null` only if
  the user explicitly asks for their own config.
- **Target format:** `{session}:{window}.{pane}` (defaults to `:0.0`). Inspect layout with
  `tmux -S "$SOCKET" list-sessions` and `tmux -S "$SOCKET" list-panes -a`, or use
  `./scripts/find-sessions.sh -S "$SOCKET"` (`--all` scans every socket in `CLAUDE_TMUX_SOCKET_DIR`;
  `-q <substring>` filters names).
- **Send literal text with `-l --`, control keys without `-l`.** Passing `-l` prevents tmux
  from interpreting words like `Enter`, `Space`, or `Escape` inside your payload as special
  keys; follow it with a separate `Enter` send. Send signals/control keys without `-l`:
  `tmux -S "$SOCKET" send-keys -t target C-c` (`C-d`, `C-z`, `Escape`). Quote inline commands
  with single quotes or ANSI-C `$'...'` so the caller shell does not expand `$VAR`.
- **PTY transport limit:** `send-keys` passes through the kernel PTY line discipline, which
  interprets control bytes (`\x03`/`\x04`) and cannot transmit `\x00`. Use files or pipes
  instead of `send-keys` whenever raw binary data is involved.
- **Synchronize output with `wait-for-text.sh`, never `tmux wait-for`.** `tmux wait-for` is
  a channel mutex, not a pane watcher. Always pass `-S "$SOCKET"` to `wait-for-text.sh` when
  polling private-socket sessions, and capture output with `-p -J` (`-J` rejoins wrapped lines).

## 3. Interactive Tool Recipes

- **Python REPL / `ipdb`:** Always prefix `PYTHON_BASIC_REPL=1` (Python 3.13+'s interactive
  PyREPL intercepts terminal control sequences and corrupts `send-keys`). Launch `python3 -q`,
  poll for `^>>>`, send code via `-l --`, interrupt with `C-c`.
- **LLDB (macOS / non-pwndbg debugging):** Launch `lldb -- ./a.out`, poll for `^\(lldb\)`,
  interrupt with `C-c`, exit with `quit` (confirm `y` if prompted). For Linux ELF / `pwndbg` /
  `pwntools` debugging, use the **`pwndbg`** skill instead.
- **Database & language CLIs (`psql`, `mysql`, `sqlite3`, `node`, `ssh`, `bash`):** Start the
  client, poll for its prompt regex via `wait-for-text.sh -S "$SOCKET"`, send one command with
  `-l --` + `Enter`, poll for the next prompt, then `capture-pane -p -J`.

## 4. Cleanup

- Remove one finished session:
  `tmux -S "$SOCKET" kill-session -t "$SESSION"`
- Remove all sessions on your private socket:
  `tmux -S "$SOCKET" list-sessions -F '#{session_name}' | xargs -r -n1 tmux -S "$SOCKET" kill-session -t`
- Tear down the entire **private** socket server only when no agent session on `$SOCKET` is
  still needed (`tmux -S "$SOCKET" kill-server`). Never run `kill-server` without `-S "$SOCKET"`,
  as that destroys the user's personal tmux server.

## Bundled Resources

- [`scripts/wait-for-text.sh`](scripts/wait-for-text.sh) — Poll a pane until a regex or fixed string (`-F`) appears or timeout expires:
  `./scripts/wait-for-text.sh -S "$SOCKET" -t session:0.0 -p 'pattern' [-F] [-T 15] [-i 0.5] [-l 1000]`
  Exits `0` on match, `1` on timeout (printing the last captured lines to stderr).
- [`scripts/find-sessions.sh`](scripts/find-sessions.sh) — Enumerate tmux sessions on a specific socket (`-S` / `-L`) or across all sockets in `CLAUDE_TMUX_SOCKET_DIR` (`--all`), with optional case-insensitive `-q <pattern>`.
