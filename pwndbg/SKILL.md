---
name: pwndbg
description: >-
  Debug a local Linux ELF program in a new or existing shared pwndbg/GDB session. Use for reproducing
  a crash under the debugger, inspecting a stopped process, stepping or setting
  breakpoints (动态调试 ELF、复现段错误、查看现场调用栈、下断点), including an
  existing pwntools debugging session. Skip static analysis, explaining a supplied
  trace, and interpreter-only debugging.
license: MIT
---

# pwndbg — Live Linux debugging

Use Linux or WSL with Bash, tmux, GDB with Python support, python3 and pwndbg
loaded by the user's GDB configuration. Run [pwndbg.sh](scripts/pwndbg.sh) from
the project directory. It loads [pre.gdb](assets/pre.gdb) before the target and
[agent.gdb](assets/agent.gdb) after initialization.

## Share the terminal

The agent and user can both attach read-write to the same named tmux session.
Use the default server and report the session name, normally `agent-pwndbg`.
For a custom socket, set `PWNDBG_SOCKET` to its absolute path and share the
command printed by `"$P" attach-cmd` with the user.

Join a live terminal in a PTY with `tmux attach -t '=agent-pwndbg'`, or use
`tmux switch-client -t '=agent-pwndbg'` from your own client on that server.
Use the user's actual session name. If an xterm-compatible PTY reports
`TERM=dumb`, prefix the attach command with `TERM=xterm-256color`.
Check the active window, prompt and partial input before typing.
The driver creates `gdb` for the debugger and
`io` for the shell. Both clients can switch windows and stay connected.
When handing back, pause automated input and polling, detach your own client
with the tmux prefix followed by `d` (default `Ctrl+b d`) and leave the session running.

## Start or resume

Set `P` to the absolute path of `scripts/pwndbg.sh`. If the checkout lacks execute
permissions, use `bash "$P"` or restore the executable bit on the required scripts.
Use the driver for incremental output and state checks. When resuming a session
such as `work`, set `PWNDBG_SESSION=work` and, if needed, `PWNDBG_WINDOW` to
the debugger window name. Export these settings for every driver invocation.
Keep the working directory and server consistent.

```bash
"$P" status
```

- For an existing session, verify the project and target. After manual input,
  recheck `"$P" status` and `"$P" tail 20`, plus `"$P" io-tail 20` when relevant.
  The saved `last` output can predate the user's work. If the driver reports
  `none`, inspect the session's windows and panes before launching anything.
  A user-created debugger in a different layout can be used directly via attach.
- For a new standalone session, run `"$P" start "$PWD/app"` with the actual target.
  Starting in a pre-existing session can add `gdb` and `io` beside the user's windows.
- For an existing project using `gdb.attach` or `gdb.debug`, read
  [the pwntools integration guide](references/pwntools.md) first. It covers
  [pwndbg-gdb](scripts/pwndbg-gdb), the `io` window and `wait-gdb`. Leave program
  input to the running script when it manages the program's I/O.

## Work from the current state

Use `"$P" cmd '…'` only at `prompt`. Single quotes preserve GDB expressions such
as `$pc`. Use `"$P" batch` with a quoted here-document for multiline GDB blocks.
After each action inspect the output and exit code before sending another.

| State or exit code | Next decision |
|---|---|
| `prompt` | Read the stop reason first. Distinguish a breakpoint, signal and normal exit. Only inspect live frames if the program is stopped. |
| `running` or 2 | Check `"$P" tail 15`. If progress is expected, use a bounded `"$P" wait -T 15`. If the program is waiting for input, use its actual input channel. Use `"$P" int` only for an intentional interruption. |
| `pager` or 3 | Dismiss pagination with `"$P" keys q Enter` and check the state again. |
| `confirm` or 4 | Read the question. Answer with `keys` only when the requested operation warrants it. |
| `dead`, `none` or 5 | A window may have exited or failed to appear. Inspect any remaining output, including `io-tail` for a driver, before relaunching. |
| 1 or 6 | Check usage, target and `status`. Inspect an existing window by attaching. Use `start -f` only for an intended restart of the driver's own single-pane debugger window. |
| 7 | Inspect the command or startup error. Report denied attach permissions without relaxing host settings. |
| 8 | Another caller may hold the lock. Wait for it to finish and recheck state. |

**A zero exit code is specific to the operation.** Plain `cmd` and `wait` normally
return 0 at the debugger prompt. `wait -e` and `input -e` can also succeed at a
program prompt. `input -W` can return while the program is running. Check
`status` before the next debugger command. Avoid chaining `run` or `continue`
with `&&` when the program might wait for input.

For a program reading directly from the `gdb` window, `input` sends one printable
ASCII line plus Enter. Use `-e` for an expected next prompt. A bare `>` from
the application does not mean GDB is ready. Use a file for binary test input.

## Inspect and report

- For a crash, capture the signal, the faulting instruction and a short backtrace
  (`"$P" cmd 'bt 8'`). Distinguish the observed failure from a suspected cause.
  Consult [the command reference](references/commands.md) for the particular
  breakpoint, stack or memory question.
- Output defaults to 80 lines. Inspect a slice with `"$P" last 30,60p` before
  another capture overwrites `last.out`. Use `ctx-quiet` during repeated stops
  and restore `ctx-std` afterward.
- Report the relevant frames, evidence and remaining uncertainty with the
  session name. Reserve `"$P" stop` for requested cleanup. It closes matching
  driver-created panes and clears the driver's saved output. A session ends
  when its last pane closes.
