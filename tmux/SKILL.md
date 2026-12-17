---
name: tmux
description: >-
  Operate live tmux sessions, windows and panes, drive interactive CLI programs or
  REPLs, and hand the same terminal between a person and the agent (分屏、查看窗格、
  向交互式终端输入、接管或交还终端). Use tmux-guide for unattended jobs and
  pwndbg for live Linux GDB debugging. Explaining a command needs no terminal access.
license: MIT
---

# tmux — Interactive terminals and handoff

Use Bash and tmux on Linux, WSL or macOS. Shared control requires tmux 3.0a+.
Set `SKILL_DIR` to the absolute path of this skill and run commands in the user's project.

## Identify the terminal first

- **New private terminal** — use the private socket below. Keep the socket and returned
  pane ID for subsequent calls. A long-lived REPL is still interactive.
- **Shared terminal or takeover** — read [the handoff procedure](references/handoff.md)
  before creating, adopting or operating the pane. Use the guarded commands throughout.
- **Existing pane** — use only the server and target identified by the user. Inspect
  `bash "$SKILL_DIR/scripts/shared-session.sh" -S "$SOCKET" status -t "$TARGET"`
  before reading or typing. If `managed=yes`, follow the handoff procedure.
  `managed=no` conveys no permission to take over a person's live input.
- **Dedicated controllers** — leave a debugger's `agent-pwndbg` session to `pwndbg`
  and background job lifecycle to `tmux-guide`. Watching a session read-only needs
  no ownership transfer.

Use `-S` for a socket path and `-L` for a server name (e.g. `-L default`). Keep
the same selector on every call. Never attach from an agent shell.

## Drive a new, agent-only REPL

Use `-f /dev/null` when starting a clean server. If the session already exists,
stop and identify it before reuse.

```bash
umask 077
SOCKET_DIR="${CLAUDE_TMUX_SOCKET_DIR:-${TMPDIR:-/tmp}/claude-tmux-sockets}"
mkdir -p "$SOCKET_DIR" || exit 1
SOCKET="$SOCKET_DIR/claude.sock"
SESSION=claude-py
WAIT="$SKILL_DIR/scripts/wait-for-text.sh"
TARGET=$(tmux -f /dev/null -S "$SOCKET" new-session -d -P -F '#{pane_id}' \
  -s "$SESSION" -n main -x 200 -y 50 -c "$PWD" env PYTHON_BASIC_REPL=1 python3 -q) || exit 1
printf 'Watch with tmux -S %q attach -r -t =%s\n' "$SOCKET" "$SESSION"
bash "$WAIT" -S "$SOCKET" -t "$TARGET" -p '^>>>[[:space:]]*$' -T 15 || exit $?
```

Share the printed monitor command with the user. Send literal text with `-l --` and
special keys separately. Reserve `C-c` for an intentional interrupt. Use files or
pipes for binary data.

```bash
tmux -S "$SOCKET" send-keys -t "$TARGET" -l -- 'print(2 + 2)' || exit 1
tmux -S "$SOCKET" send-keys -t "$TARGET" Enter || exit 1
bash "$WAIT" -S "$SOCKET" -t "$TARGET" -p '^4[[:space:]]*$' -T 10 || exit $?
tmux -S "$SOCKET" capture-pane -p -J -t "$TARGET" -S -20
```

[wait-for-text.sh](scripts/wait-for-text.sh) searches the screen **and history**.
A repeated prompt or echoed command can match immediately. Prefer a distinctive
output line for this turn and confirm the current prompt before sending more.
Use `-F` for literal text and `-l N` to limit history. A timeout (exit 1) prints
the capture to stderr. On a control interruption (exit 3), stop and check
`status`. Never replay input automatically.

## Manage the requested layout

- List sessions on the selected socket with
  `bash "$SKILL_DIR/scripts/find-sessions.sh" -S "$SOCKET" -q "$NAME"`.
  [find-sessions.sh](scripts/find-sessions.sh) accepts a case-insensitive name
  substring. Omit `-q` to list all on that socket. `--all` scans the agent socket directory.
- Inspect panes in one session with `tmux -S "$SOCKET" list-panes -s -t "=$SESSION" -F '#{session_name}:#{window_index}.#{pane_index} #{pane_id} #{pane_current_command}'`.
  Prefer a returned pane ID to an assumed index such as `0.0`.
- To split an agent-only pane side by side, use
  `tmux -S "$SOCKET" split-window -d -h -t "$TARGET" -c "$PWD" -P -F '#{pane_id}'`.
  Use `-v` for a top/bottom split.
- Exit the program normally when finished. If cleanup is needed, close only the
  disposable pane you created with `tmux -S "$SOCKET" kill-pane -t "$TARGET"`.
  Preserve shared state, the user's other panes and any session requested for later use.
