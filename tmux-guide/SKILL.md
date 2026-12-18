---
name: tmux-guide
description: >-
  Run unattended builds, tests and services in named tmux sessions. Check logs,
  exit status or service readiness, including jobs already running in a user's
  session (后台跑测试、启动常驻服务、查看后台任务退出码). Use tmux for interactive work.
license: MIT
---

# tmux-guide — Unattended jobs and services

Use Bash and tmux on Linux, WSL or macOS. Choose this workflow when the program
can run unattended and needs to outlive the current shell call. If an existing runner
already tracks the job, inspect it there. Check whether a timed-out command is still
running before starting another copy.

- A build, test suite or training run has a **final result**. Collect its exit status.
- A foreground dev server or watcher has a **readiness condition**. Verify it and
  leave the service running for the requested lifetime.
- For live Linux debugging use `pwndbg`. For an interactive shell or REPL use `tmux`.

## Rejoin by name

The user and agent can both attach read-write to any requested session. On the
default server, give the user just the session name. For a custom server include
the same `-L name` or `-S path` in the attach command and all subsequent calls.

For an existing job, use the supplied name and locate the running or finished
pane before considering a new launch. Keep the pane ID for checks even if a
client switches windows.

```bash
SESSION=agent-tests
tmux -L default list-panes -s -t "=$SESSION:" \
  -F '#{window_name} #{pane_id} #{pane_current_command} dead=#{pane_dead}'
```

For live input, run `tmux attach -t "=$SESSION"` in a PTY outside tmux, or
`tmux switch-client -t "=$SESSION"` inside your own client on the same server.
If an xterm-compatible PTY reports `TERM=dumb`, prefix the attach command with
`TERM=xterm-256color`. Check the current screen and any pending input first.
Detach your own client with the prefix followed by `d` (default `Ctrl+b d`).

## Launch once

From the project directory, choose an unused name such as `agent-<task>` and
run the task in the foreground of its pane. For a name collision, inspect the
existing job first to avoid launching a second copy.

```bash
SESSION=agent-tests
JOB=(python3 -m unittest discover)
PANE=$(tmux -L default new-session -d -P -F '#{pane_id}' -s "$SESSION" \
  -c "$PWD" -x 200 -y 50 bash -c '
    tmux set-option -w -t "$TMUX_PANE" remain-on-exit on || exit 125
    exec "$@"
  ' job "${JOB[@]}") || exit 1
printf 'Session %s, pane %s\n' "$SESSION" "$PANE"
```

The wrapper sets `remain-on-exit` **inside the new window before executing the job**.
Even a fast failure leaves the pane and its exit status available. Keep the program
in the foreground so tmux tracks its lifetime. For pipelines use a script or
`JOB=(bash -o pipefail -c '...')`. Save full logs to a file when required, since
pane history is bounded.

## Inspect and finish

```bash
actual=$(tmux -L default display-message -p -t "$PANE" '#{session_name} #{pane_id}') || exit 1
[[ "$actual" == "$SESSION $PANE" ]] || exit 1
tmux -L default display-message -p -t "$PANE" \
  'session=#{session_name} pane=#{pane_id} dead=#{pane_dead} exit=#{pane_dead_status} signal=#{pane_dead_signal}'
tmux -L default capture-pane -p -J -t "$PANE" -S -80
```

- Verify the returned session and pane match this job. If either is missing or
  changed, report the result as unknown. Never infer success from a vanished pane.
- `dead=0` means the process is still alive. For finite tasks check again at bounded
  intervals. For a service verify its startup message or requested local health check.
- `dead=1` means it finished. Report the exit code or signal and relevant output.
  An empty status without a signal is inconclusive. A successful launch alone says
  nothing about the job's result.
- To stop a running service when requested, send
  `tmux -L default send-keys -t "$PANE" C-c` and verify it stopped. If still running,
  inspect the output before escalating.
- Leave the session available and report its name with the result. A finished
  pane retains output and exit status. For a shell in that session, open a new
  window with `tmux -L default new-window -t "=$SESSION:" -c "$PWD"`.
- When cleanup is requested, verify the exact session, pane and finished
  status again, then close just that pane with `tmux -L default kill-pane -t "$PANE"`.
