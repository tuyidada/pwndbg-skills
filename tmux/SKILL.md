---
name: tmux
description: >
  Control interactive CLI programs/REPLs and shared human-AI TTYs inside tmux by sending
  keystrokes, synchronizing on prompts, capturing pane output, and transferring control
  safely between a human and an AI.
  Use whenever the user asks to operate tmux, split panes, start or drive an interactive
  REPL or TTY tool (python3, ipdb, node, psql, mysql, sqlite3, ssh, lldb, interactive
  shell), send keystrokes/control keys to a live terminal program, or share one terminal
  between a human and an AI with handoff/takeover — including Chinese prompts like 操作
  tmux、分屏、启动交互式终端/REPL、向交互式命令行发输入、共享终端、人机轮流使用、接管
  这个 session、把终端交给我/交给 AI、用 lldb 调试.
  Do NOT use for Linux ELF / pwndbg / pwntools debugging (use the `pwndbg` skill instead),
  and do NOT use for fire-and-forget long-running builds, test suites, or background
  daemons that do not require interactive keystrokes (use the `tmux-guide` skill instead).
compatibility: Requires Linux or macOS with tmux 3.0a+ and bash.
license: MIT
---

# tmux — Interactive TTY & Shared Human-AI Session Controller

Drive interactive terminal programs on a **private tmux socket** so agent sessions stay
completely isolated from the user's personal tmux server and custom `.tmux.conf`.
For a TTY shared by a human and an AI, use the pane-level control protocol in section 2
instead of sending raw tmux input from both sides.

> Script paths below are relative to this skill's directory.

## Choose the Right Skill

| Need | Skill |
|---|---|
| Interactive REPL or TTY app (`python3`, `ipdb`, `psql`, `mysql`, `node`, `ssh`, `lldb`, multi-pane TUI) | **This skill (`tmux`)** |
| One live terminal alternating between a human and AI, with explicit takeover/return | **This skill (`tmux`) — Shared Session** |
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

## 2. Shared Human-AI Session & Handoff

`scripts/shared-session.sh` turns one pane into a persistent terminal with an explicit
controller. The human and AI take turns on the **same process, cwd, environment, socket,
and screen**; neither side needs to restart the TTY.

```bash
SOCKET="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}/claude.sock"
SHARE=./scripts/shared-session.sh
SESSION=shared-repl
TARGET="$SESSION:0.0"

# Create a detached session. Default controller is ai; use --owner human if the human goes first.
$SHARE -S "$SOCKET" new "$SESSION"

# AI-only guarded input/output. Pass --expect-generation N after a handoff/claim to reject stale turns.
$SHARE -S "$SOCKET" send -t "$TARGET" -- 'python3 -q'
$SHARE -S "$SOCKET" read -t "$TARGET"
$SHARE -S "$SOCKET" snapshot -t "$TARGET" -n 80

# AI yields because the human must type a password, choose a menu item, or take over debugging.
$SHARE -S "$SOCKET" to-human -t "$TARGET" --note 'need human input at prompt' --expect-generation 1
# The printed human_attach_read_write command is for the human to run. The AI never attaches.

# After the human clears sensitive output and detaches (or reattaches read-only), the human
# explicitly returns control in chat. AI claims with the generation printed by to-human.
$SHARE -S "$SOCKET" to-ai -t "$TARGET" --expect-generation 2 --clear-history --note 'human finished'
$SHARE -S "$SOCKET" snapshot -t "$TARGET" -n 60
```

### Control model

- State lives on the pane as tmux options: owner (`ai` / `human`), monotonic generation,
  last-transition timestamp/note, and the AI output mark. It follows the live TTY and
  disappears when the pane closes.
- `to-human` immediately disables AI `send`, `keys`, `read`, and `snapshot`. The human may
  also run `to-human` from another shell to preempt the AI. A human can always reclaim
  control; the AI must stop and must not retry or fight for ownership.
- `to-ai` transitions control only after the human says they are done. It refuses while any
  **read-write** tmux client is attached to that session. The human must detach or reattach
  read-only first, so they do not type over the AI.
- The generated `attach` command is read-only while AI owns the pane and read-write while
  the human owns it. A read-only client can watch AI work without blocking it. A read-write
  client while AI owns the pane makes all AI guards fail closed (`exit 3`).
- Ownership changes increment `generation`. Pass `--expect-generation N` to guarded commands
  when acting on a claim so a stale AI turn cannot affect a newer ownership epoch.
  `wait-for-text.sh` records the generation automatically and exits `3` if control changes,
  a read-write client attaches, or the pane dies.
- The AI must use only the wrapper's `send` / `keys` / `read` / `snapshot` for a managed pane.
  Raw `tmux send-keys` or `capture-pane` bypasses the guard and is forbidden in shared mode.
  `read` is for append-only/line-oriented output; use `snapshot` for full-screen TUIs or
  after screen-clearing commands.

### Interaction and privacy rules

- **One writer at a time.** tmux itself allows concurrent input and cannot attribute
  keystrokes to a role. Treat the control state as a cooperative lease: human announces or
  runs `to-human`, AI stops; human detaches/reattaches read-only, AI resumes.
- **Resync after every human handoff.** The live state survives, but the AI's plan may be
  stale. After `to-ai`, call `snapshot` and inspect the prompt/current process before acting;
  never replay commands from before the handoff.
- **Sensitive input:** while `owner=human`, AI `read`/`snapshot` are refused, so AI cannot
  capture passwords, tokens, or verification codes during human control. Before returning
  control, the human should clear any visibly echoed secret and exit secret prompts. Use
  `to-ai --clear-history` when scrollback may contain sensitive data; it clears tmux history,
  not already-visible screen contents. Never place secrets in `--note`.
- **Bounded waits:** never use an unbounded polling loop. `wait-for-text.sh` aborts with
  exit `3` when human control or a read-write client interrupts the wait. On `exit 3`, stop
  and re-check `status`; do not automatically resend the last command.
- **Existing human sessions:** use `adopt -t TARGET` only when the user explicitly authorizes
  that exact pane. `adopt` defaults to `owner=human`; do not enumerate or adopt unrelated
  panes. If the user explicitly asks AI to take over and no read-write client is attached,
  `adopt --owner ai` may start directly in AI mode; otherwise adopt as human and transfer to
  AI with `to-ai` after the read-write client detaches. To adopt on the user's default tmux
  server, pass `-L default` only for the named, authorized session. For new shared sessions,
  prefer a private `-S "$SOCKET"`.
- **Trust boundary:** the guards protect against mistakes and stale automation among clients
  sharing one Unix account; they are not an OS sandbox or cryptographic authentication.
  Another process with access to the socket can bypass tmux. Keep the socket and lock
  directory private (`umask 077`), and assume the human and AI must run on the same host,
  user, and filesystem namespace to attach to the same socket.
  On macOS, a `mkdir` fallback lock can remain after `SIGKILL` or a host crash. After a lock
  timeout, confirm no shared command is active before removing the empty stale lock directory
  with `rmdir`. Keep `-S` socket paths below the macOS 104-byte `sun_path` limit.
- **Role scope:** this protocol models one human role and one AI role. It does not arbitrate
  between multiple independent AI agents; give them separate panes or serialize their AI
  turns externally before using a shared pane.

## 3. Core Conventions & Footguns

- **For agent-only and new sessions, always use `-S "$SOCKET"`, never `-L "$SOCKET"`.**
  `-S` takes a filesystem path (`$CLAUDE_TMUX_SOCKET_DIR/claude.sock`); `-L` takes a bare
  socket name and fails on paths containing `/`. Keep all agent sockets under
  `CLAUDE_TMUX_SOCKET_DIR` (default `${TMPDIR:-/tmp}/claude-tmux-sockets`) so sessions stay
  discoverable and easy to clean up. The only normal exception is explicitly adopting a
  user-authorized existing session by its default-server name
  (`shared-session.sh -L default adopt -t ...`).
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
  If no socket option is supplied, it uses the socket in `$TMUX` or the default server.
  Every polling iteration checks shared control and captures output under the same pane lock.
  It exits `3` if an unmanaged pane becomes managed, control changes, or a client check fails.

## 4. Interactive Tool Recipes

- **Python REPL / `ipdb`:** Always prefix `PYTHON_BASIC_REPL=1` (Python 3.13+'s interactive
  PyREPL intercepts terminal control sequences and corrupts `send-keys`). Launch `python3 -q`,
  poll for `^>>>`, send code via `-l --`, interrupt with `C-c`.
- **LLDB (macOS / non-pwndbg debugging):** Launch `lldb -- ./a.out`, poll for `^\(lldb\)`,
  interrupt with `C-c`, exit with `quit` (confirm `y` if prompted). For Linux ELF / `pwndbg` /
  `pwntools` debugging, use the **`pwndbg`** skill instead.
- **Database & language CLIs (`psql`, `mysql`, `sqlite3`, `node`, `ssh`, `bash`):** Start the
  client, poll for its prompt regex via `wait-for-text.sh -S "$SOCKET"`, send one command with
  `-l --` + `Enter`, poll for the next prompt, then `capture-pane -p -J`.

## 5. Cleanup

- Remove one finished session:
  `tmux -S "$SOCKET" kill-session -t "$SESSION"`
- Remove all sessions on your private socket:
  `tmux -S "$SOCKET" list-sessions -F '#{session_name}' | xargs -r -n1 tmux -S "$SOCKET" kill-session -t`
- Tear down the entire **private** socket server only when no agent session on `$SOCKET` is
  still needed (`tmux -S "$SOCKET" kill-server`). Never run `kill-server` without `-S "$SOCKET"`,
  as that destroys the user's personal tmux server.
- Before closing a shared session, confirm no human-only step or unsaved interactive state is
  still in progress. Killing the pane also destroys its control metadata.

## Bundled Resources

- [`scripts/shared-session.sh`](scripts/shared-session.sh) — Pane-level human/AI control lease:
  `new`, `adopt`, `status`, `attach`, `to-human`, `to-ai`, guarded `send`/`keys`/`read`/`snapshot`,
  `wait-snapshot`, and script-facing `check`. Exit codes: `0` ok, `1` usage/error, `2` missing pane/server,
  `3` control conflict, `4` state-lock timeout.
- [`scripts/wait-for-text.sh`](scripts/wait-for-text.sh) — Poll a pane until a regex or fixed string (`-F`) appears or timeout expires:
  `./scripts/wait-for-text.sh -S "$SOCKET" -t session:0.0 -p 'pattern' [-F] [-T 15] [-i 0.5] [-l 1000]`
  Exits `0` on match, `1` on timeout (printing the last captured lines to stderr), or `3` if
  shared-session control is interrupted.
- [`scripts/find-sessions.sh`](scripts/find-sessions.sh) — Enumerate tmux sessions on a specific socket (`-S` / `-L`) or across all sockets in `CLAUDE_TMUX_SOCKET_DIR` (`--all`), with optional case-insensitive `-q <pattern>`.
