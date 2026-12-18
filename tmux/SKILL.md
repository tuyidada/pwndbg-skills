---
name: tmux
description: >-
  Create or join a named tmux session, split panes, run interactive programs and
  REPLs, or continue in the same terminal as the user (进入已有会话、分屏、接着操作、
  把终端留给我). Use tmux-guide for unattended jobs and pwndbg for live Linux GDB debugging.
license: MIT
---

# tmux — Shared interactive terminals

The user and agent can both attach read-write, whoever created the session.
Use the default tmux server so the session name is enough to reconnect.
For a specified server, keep the same `-L name` or `-S path` on each call.

## Join or create

For a request like “接着用 work”, run this in an interactive terminal with a
PTY. Keep the terminal open for input. Use the actual session name.

```bash
tmux attach -t '=work'
```

- For a new shell, run `tmux new-session -s work -c "$PWD"`. When either creating
  or rejoining is intended, use `tmux new-session -A -s work`.
- When asked to resume an existing session, use an exact target (`=work`).
  If missing, check `tmux ls` and the server before proceeding.
- Inside tmux, use `tmux switch-client -t '=work'` on your own client. For
  launchers running inside another server, see [connection details](references/handoff.md).
- If attach reports `terminal does not support clear` and the PTY has
  `TERM=dumb`, set a matching terminal type for that call, e.g.
  `TERM=xterm-256color tmux attach -t '=work'` in an xterm-compatible PTY.
- Read the current screen, active pane, prompt and any partial input before
  typing. A person can stay attached and change the terminal between turns.
  When the user wants to type, pause automated input and polling.

Detach your own client with the tmux prefix followed by `d` (default `Ctrl+b d`).
Leave the session running and give the user its name, e.g. `work`. For a custom
server include its attach command. Close a pane only when cleanup is requested.

## Inspect a pane or run a single action

Use native tmux commands for layout, noninteractive tools and short checks.
From a separate shell, identify the requested pane by ID. This example uses the
default server explicitly, including when the caller has a different `$TMUX`.

```bash
SESSION=work
tmux -L default list-panes -s -t "=$SESSION:" \
  -F '#{window_index}.#{pane_index} #{pane_id} #{pane_current_command} #{pane_current_path}'
```

Use the actual ID from the listing in place of `%3`. For an existing Python
prompt, check the screen first, then send literal text and Enter.

```bash
TARGET=%3
tmux -L default capture-pane -p -J -t "$TARGET" -S -20
tmux -L default send-keys -t "$TARGET" -l -- 'print(2 + 2)' \; send-keys -t "$TARGET" Enter
```

- For a side-by-side split, run `tmux -L default split-window -d -h -t "$TARGET" -c "$PWD" -P -F '#{pane_id}'`.
  Use `-v` for a top/bottom split. For a new Python REPL use `PYTHON_BASIC_REPL=1 python3 -q`.
- For optional bounded polling use `bash "$SKILL_DIR/scripts/wait-for-text.sh" -L default -t "$TARGET" -p '^4[[:space:]]*$' -T 10`,
  with `SKILL_DIR` pointing to this skill. [wait-for-text.sh](scripts/wait-for-text.sh)
  searches the screen and history (`-l N` lines, `-F` for literal text). A match
  can be old or echoed. Recheck the prompt before continuing. Timeout prints
  the capture to stderr and returns 1. An unavailable pane returns 3.
- To filter sessions by name, [find-sessions.sh](scripts/find-sessions.sh) supports
  `-q substring` and the same server selectors.
