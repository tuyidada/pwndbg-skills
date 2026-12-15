---
name: tmux-guide
description: >
  Offload non-interactive long-running tasks and indefinite background daemons into
  detached `agent-`-prefixed tmux sessions so shell tool calls never time out and final
  logs/exit codes stay inspectable. Use before running any task expected to exceed 2 minutes
  (large builds, package installs, full test suites, dataset pipelines, model training),
  before starting indefinite background processes (dev servers, port forwarding, file
  watchers), whenever a shell command reports `timeout after 120000ms`, or when the user
  asks to run a job in the background — including Chinese prompts like 后台运行、长时间编译/
  测试/训练、启动开发服务器、端口转发、命令超时. Do NOT use for quick commands (<2 min),
  interactive CLIs/REPLs requiring keystrokes or prompt polling, shared human-AI terminal
  handoff (use `tmux`), or Linux ELF / pwndbg debugging (use `pwndbg`).
compatibility: Requires Linux or macOS with tmux and bash.
license: MIT
---

# tmux-guide — Background & Long-Running Task Runner

Run non-interactive long jobs and background services in detached `agent-<task>` tmux
sessions on the default tmux server, inspect logs via `capture-pane`, and clean up safely
without ever touching the user's own sessions.

## Choose the Right Skill

| Need | Skill |
|---|---|
| Finite job >2 min (build, install, test suite, training) or daemon (dev server, tunnel) | **This skill (`tmux-guide`)** |
| Interactive CLI/REPL needing keystrokes & prompt polling (`python3`, `psql`, `lldb`) | **`tmux`** |
| Shared human-AI TTY / handoff / takeover of a live terminal session | **`tmux`** |
| Linux ELF / `pwndbg` / `pwntools` debugging | **`pwndbg`** |

## 1. Start a Background Session

Check whether the session name is already taken before creating it so reruns do not fail
with `duplicate session`:

```bash
SESSION="agent-vite-dev"                              # always start with `agent-`
tmux has-session -t "$SESSION" 2>/dev/null && echo "already running"

tmux new-session -d -s "$SESSION" -x 200 -y 50 \
  bash -c 'cd /abs/path/to/project && <command to run>; echo "Process exited with $?"; sleep infinity'
```

**Why each part of this template matters:**
- **`agent-` prefix:** Keeps agent-managed jobs strictly separated from the user's personal
  tmux sessions during listing and cleanup.
- **`bash -c 'cd /abs/path && ...'`:** Guarantees the expected working directory even if the
  tmux server was started elsewhere. (Escape any embedded single quotes or invoke a script.)
- **`echo "Process exited with $?"; sleep infinity`:** Without `sleep infinity`, tmux
  immediately destroys the pane when the command finishes or crashes, wiping the exit code
  and final error traceback before you can read them.
- **`-x 200 -y 50`:** Prevents narrow 80-column wrapping from splitting URLs and stack traces.

Right after launching, share a read-only monitor command with the user:
`tmux attach -r -t agent-vite-dev`

## 2. Inspect Status & Logs (Never Attach)

- **List agent sessions only:**
  ```bash
  tmux list-sessions -F '#{session_name}	#{session_created_string}' 2>/dev/null | grep '^agent-' || true
  ```
- **Read recent output (non-blocking):**
  ```bash
  tmux capture-pane -p -J -t agent-vite-dev -S -80
  ```
  (`-J` rejoins wrapped lines; increase `-S -300` when scanning longer build or test logs.)
- **Detect finite-job completion:** Look for `Process exited with <N>` at the bottom of
  `capture-pane` output. Avoid tight shell polling loops — check periodically or after other
  work.
- **Never run `tmux attach`:** Agent shell tools are non-interactive; attaching hangs the
  command until timeout.

## 3. Stop & Clean Up Safely

- **Finished finite job** (pane already shows `Process exited with ...`):
  ```bash
  tmux kill-session -t agent-build
  ```
- **Running daemon / dev server** (send `Ctrl-C` first so child servers release ports/locks cleanly):
  ```bash
  tmux send-keys -t agent-vite-dev C-c
  sleep 1
  tmux kill-session -t agent-vite-dev
  ```

**Strict isolation boundaries:**
- Never run `tmux kill-server` — the default tmux server may host the user's personal sessions.
- Never send keys to or kill any session whose name does not start with `agent-`.
