---
name: pwndbg
description: >-
  Debug a local Linux ELF program in a live pwndbg/GDB session. Use for reproducing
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

Use this controller for the debugger's entire lifecycle. Its private tmux session
(default `agent-pwndbg`) contains `gdb` and `io` windows. Human observation is
read-only while the agent drives it. Do not send raw tmux input, adopt its panes
for shared control or wrap the debugger in another background session.

## Start or resume

Set `P` to the absolute path of `scripts/pwndbg.sh`. If the checkout lacks execute
permissions, use `bash "$P"` or restore the executable bit on the required scripts.
Keep the same working directory, `PWNDBG_SOCKET` and `PWNDBG_SESSION` across calls.

```bash
"$P" status
```

- For an existing session, verify the project and target against the user's
  request. Check `"$P" tail 20` before acting. Reusing an existing session can
  return success even while the program is running. Identical relative arguments
  in different directories may refer to different files.
- For a new standalone session, run `"$P" start "$PWD/app"` with the actual target.
  Share the output of `"$P" attach-cmd` for read-only observation.
- For an existing project using `gdb.attach` or `gdb.debug`, read
  [the pwntools integration guide](references/pwntools.md) first. It covers
  [pwndbg-gdb](scripts/pwndbg-gdb), the `io` window and `wait-gdb`. Leave program
  input to the driver. This is distinct from a human taking over a terminal.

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
| 1 or 6 | Check usage, target and `status`. A different live target is refused. `start -f` replaces the current debugger and loses its state. |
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
- Report the relevant frames, evidence and remaining uncertainty. Save needed
  results before `"$P" stop`, which closes both windows and removes the session
  state. Stop only a disposable session created for this task. Preserve a session
  the user wants to keep, and cease automated input before yielding it.
