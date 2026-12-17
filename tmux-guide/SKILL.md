---
name: tmux-guide
description: >-
  Run unattended builds, tests and services in detached tmux sessions. Check logs,
  exit status or service readiness after launch (后台跑测试、启动常驻服务、查看后台任务退出码).
  Use tmux for live input or handoff. Duration or a timeout alone does not require
  a detached session.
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
- If someone needs to answer prompts or take over the terminal, use `tmux`. Live
  Linux debugging with GDB belongs to `pwndbg` even when it takes a long time.

## Launch once

From the project directory, choose an unused `agent-<task>` name using letters,
digits and hyphens. Run a foreground command. This example uses the default server.
If the user specifies another socket,
use it consistently for the outer tmux calls and the monitor command.

```bash
SESSION=agent-tests
JOB=(python3 -m unittest discover)
PANE=$(tmux -L default new-session -d -P -F '#{pane_id}' -s "$SESSION" \
  -c "$PWD" -x 200 -y 50 bash -c '
    tmux set-option -w -t "$TMUX_PANE" remain-on-exit on || exit 125
    exec "$@"
  ' job "${JOB[@]}") || exit 1
printf 'Pane %s\nWatch with tmux -L default attach -r -t =%s\n' "$PANE" "$SESSION"
```

Keep the socket, session name and returned pane ID (e.g. `%7`) for later calls.
If creation fails, stop there. A duplicate name grants no control over that session.
Share the printed watch command with the user. The agent can inspect without attaching.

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
- After collecting the result, release only the finished pane you created with
  `tmux -L default kill-pane -t "$PANE"` unless the user wants it preserved.
  A name prefix alone never establishes ownership. Avoid bulk cleanup and `kill-server`.
